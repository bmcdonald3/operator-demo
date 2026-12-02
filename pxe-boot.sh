#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

BMC_HOST=${BMC_HOST:-172.24.0.3}
BMC_USER=${BMC_USER:-root}
BOOT_MAC=${BOOT_MAC:-a4:bf:01:3f:6b:40}
BOOT_IP=${BOOT_IP:-172.23.0.3}
SERVER_IP=${SERVER_IP:-172.23.0.1}
INTERFACE=${INTERFACE:-bond0}
KUBE_CONTEXT=${KUBE_CONTEXT:-kind-openchami-dev}
CP_NAME=${CP_NAME:-testcluster}
NAMESPACE=openchami-${CP_NAME}
NODE_XNAME=${NODE_XNAME:-x1000c0s0b0n0}
IMAGE_DIR=${IMAGE_DIR:-/data/boot-images}
SQUASHFS_IMAGE=${SQUASHFS_IMAGE:-sles15-compute-pxe.squashfs}
BOOT_PORT=${BOOT_PORT:-18080}
IMAGE_PORT=${IMAGE_PORT:-18081}
SMD_PORT=${SMD_PORT:-18082}
MODE=${1:---run}
umask 077

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
step() { printf '\n=== %s ===\n' "$*"; }

case "$MODE" in
  --check|--prepare|--run) ;;
  *) fail 'usage: bash test/pxe-boot.sh [--check|--prepare|--run]' ;;
esac
if [[ $MODE != --check ]]; then
  printf 'Preparation registers %s (%s) in SMD and boot-service, which remain after this script exits.\n' "$NODE_XNAME" "$BOOT_MAC" >&2
fi

for tool in curl jq kubectl ip systemctl podman dhcpd dnsmasq perl python3; do
  command -v "$tool" >/dev/null || fail "missing required command: $tool"
done
[[ $EUID -eq 0 ]] || fail 'run this script as root on the provisioning host'
[[ -n ${BMC_PASSWORD:-} ]] || { read -r -s -p "Password for ${BMC_USER}@${BMC_HOST}: " BMC_PASSWORD; printf '\n'; }
[[ -n $BMC_PASSWORD ]] || fail 'BMC password is required'
export NO_PROXY="${NO_PROXY:+$NO_PROXY,}${BMC_HOST},${SERVER_IP},127.0.0.1,localhost"
export no_proxy="${no_proxy:+$no_proxy,}${BMC_HOST},${SERVER_IP},127.0.0.1,localhost"

step 'Check the provisioning host and operator'
ip -4 addr show dev "$INTERFACE" | grep -Fq "$SERVER_IP/" || fail "$SERVER_IP is not configured on $INTERFACE"
kubectl --context "$KUBE_CONTEXT" -n default get openchamicontrolplane "$CP_NAME" -o json |
  jq -e '.status.phase == "Ready"' >/dev/null || fail 'control plane is not Ready'
systemctl is-active --quiet dhcpd || fail 'expected the existing dhcpd service to be active'
systemctl is-active --quiet coredhcp || fail 'expected the existing coredhcp service to be active'

step 'Check the BMC and boot NIC'
SYSTEMS=$(curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" "https://$BMC_HOST/redfish/v1/Systems")
SYSTEM_PATH=$(jq -er '.Members | if length == 1 then .[0]["@odata.id"] else error("expected one system") end' <<<"$SYSTEMS")
SYSTEM=$(curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" "https://$BMC_HOST$SYSTEM_PATH")
jq '{Name, Model, PowerState, Boot}' <<<"$SYSTEM"
NIC_PATH=$(jq -er '.EthernetInterfaces["@odata.id"]' <<<"$SYSTEM")
NICS=$(curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" "https://$BMC_HOST$NIC_PATH")
FOUND=0
while IFS= read -r nic; do
  NIC=$(curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" "https://$BMC_HOST$nic")
  jq -c '{Id, Name, MACAddress, LinkStatus}' <<<"$NIC"
  if jq -e --arg mac "$BOOT_MAC" '(.MACAddress // "" | ascii_downcase | gsub("-"; ":")) == ($mac | ascii_downcase | gsub("-"; ":"))' <<<"$NIC" >/dev/null; then
    FOUND=1
  fi
done < <(jq -r '.Members[]?["@odata.id"]' <<<"$NICS")
[[ $FOUND == 1 ]] || fail "boot MAC $BOOT_MAC was not found on the BMC system"
printf '\nPreflight passed for %s (%s).\n' "$BOOT_IP" "$BOOT_MAC"
[[ $MODE != --check ]] || exit 0

step 'Check local boot images and ports'
for image in vmlinuz initrd "$SQUASHFS_IMAGE"; do
  [[ -s $IMAGE_DIR/$image ]] || fail "missing boot image: $IMAGE_DIR/$image"
done
for port in "$BOOT_PORT" "$IMAGE_PORT" "$SMD_PORT"; do
  if ss -H -ltn "sport = :$port" | grep -q .; then fail "TCP port $port is already in use"; fi
done
[[ -r /etc/dhcpd.conf && -r /etc/dhcpd.conf.d/ice.conf ]] || fail 'expected the host ISC DHCP configuration'

WORK=$(mktemp -d /tmp/openchami-pxe.XXXXXXXX)
TFTP_DIR=''
PIDS=()
SOL_PID=''
DHCP_STOPPED=0
COREDHCP_STOPPED=0
cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if [[ -n $SOL_PID ]]; then
    kill "$SOL_PID" 2>/dev/null || true
    IPMI_PASSWORD="${BMC_PASSWORD:-}" ipmitool -I lanplus -H "$BMC_HOST" -U "$BMC_USER" -E sol deactivate >/dev/null 2>&1 || true
  fi
  for pid in "${PIDS[@]}"; do [[ -z $pid ]] || kill "$pid" 2>/dev/null || true; done
  for pid in "${PIDS[@]}"; do [[ -z $pid ]] || wait "$pid" 2>/dev/null || true; done
  if (( DHCP_STOPPED )); then
    systemctl --no-ask-password start dhcpd 2>/dev/null || { printf 'ERROR: could not restore dhcpd; check systemctl status dhcpd\n' >&2; status=1; }
  fi
  if (( COREDHCP_STOPPED )); then
    systemctl --no-ask-password start coredhcp 2>/dev/null || { printf 'ERROR: could not restore coredhcp; check systemctl status coredhcp\n' >&2; status=1; }
  fi
  if [[ -n $TFTP_DIR ]]; then rm -rf "$TFTP_DIR"; fi
  rm -rf "$WORK"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

kc() { kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }
start_forward() {
  local service=$1 address=$2 local_port=$3 remote_port=$4
  kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" port-forward --address "$address" "svc/$service" "$local_port:$remote_port" >"$WORK/$service-forward.log" 2>&1 &
  local pid=$!
  PIDS+=("$pid")
  for attempt in {1..30}; do
    if grep -q 'Forwarding from' "$WORK/$service-forward.log"; then return; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  cat "$WORK/$service-forward.log" >&2
  fail "could not forward $service"
}
mint_token() {
  kc exec deploy/tokensmith -- /usr/local/bin/tokensmith user-token create \
    --subject pxe-test --audience "$1" --scopes "$2" \
    --key-file /var/lib/tokensmith/keys/private.pem --enable-local-user-mint | tr -d '\r\n'
}

step 'Connect to operator-managed services'
start_forward smd 127.0.0.1 "$SMD_PORT" 27779
start_forward boot-service "$SERVER_IP" "$BOOT_PORT" 27778
SMD_URL=http://127.0.0.1:$SMD_PORT
BSS_URL=http://$SERVER_IP:$BOOT_PORT
SMD_TOKEN=$(mint_token hsm 'node:read,node:write')
BSS_TOKEN=$(mint_token boot-service 'boot:read,boot:write,node:read,node:write')
[[ -n $SMD_TOKEN && -n $BSS_TOKEN ]] || fail 'could not mint service tokens'

step 'Register the node in SMD'
ETH_ID=${BOOT_MAC//:/}
ETH_ID=${ETH_ID,,}
curl -fsS -H "Authorization: Bearer $SMD_TOKEN" "$SMD_URL/hsm/v2/State/Components" >"$WORK/components.json"
curl -fsS -H "Authorization: Bearer $SMD_TOKEN" "$SMD_URL/hsm/v2/Inventory/EthernetInterfaces" >"$WORK/interfaces.json"
if ! jq -e --arg node "$NODE_XNAME" '[.Components[]? | select(.ID == $node)] | length == 1' "$WORK/components.json" >/dev/null; then
  jq -nc --arg node "$NODE_XNAME" '{Components:[{ID:$node,Type:"Node",State:"Ready",Flag:"OK",Enabled:true,Role:"Compute",Arch:"X86"}]}' |
    curl -fsS -X POST -H "Authorization: Bearer $SMD_TOKEN" -H 'Content-Type: application/json' --data-binary @- "$SMD_URL/hsm/v2/State/Components" >/dev/null
fi
if jq -e --arg mac "$BOOT_MAC" --arg node "$NODE_XNAME" '[.[]? | select((.MACAddress // "" | ascii_downcase) == ($mac | ascii_downcase)) | select(.ComponentID != $node)] | length > 0' "$WORK/interfaces.json" >/dev/null; then
  fail "SMD already assigns $BOOT_MAC to another node"
fi
if ! jq -e --arg mac "$BOOT_MAC" --arg node "$NODE_XNAME" '[.[]? | select((.MACAddress // "" | ascii_downcase) == ($mac | ascii_downcase) and .ComponentID == $node)] | length == 1' "$WORK/interfaces.json" >/dev/null; then
  jq -nc --arg id "$ETH_ID" --arg mac "$BOOT_MAC" --arg node "$NODE_XNAME" --arg ip "$BOOT_IP" '{ID:$id,MACAddress:$mac,IPAddress:$ip,ComponentID:$node,Type:"Node"}' |
    curl -fsS -X POST -H "Authorization: Bearer $SMD_TOKEN" -H 'Content-Type: application/json' --data-binary @- "$SMD_URL/hsm/v2/Inventory/EthernetInterfaces" >/dev/null
fi

step 'Synchronize boot-service and configure the local boot images'
if ! curl -fsS -H "Authorization: Bearer $BSS_TOKEN" "$BSS_URL/nodes" |
  jq -e --arg node "$NODE_XNAME" '[.[]? | select(.spec.xname == $node)] | length == 1' >/dev/null; then
  jq -nc --arg node "$NODE_XNAME" --arg mac "$BOOT_MAC" \
    '{apiVersion:"boot.openchami.io/v1",kind:"Node",metadata:{name:$node},spec:{xname:$node,bootMac:$mac,role:"Compute"}}' |
    curl -fsS -X POST -H "Authorization: Bearer $BSS_TOKEN" -H 'Content-Type: application/json' --data-binary @- "$BSS_URL/nodes" >/dev/null
fi
IMAGE_URL=http://$SERVER_IP:$IMAGE_PORT
BOOTIF_MAC=01-${BOOT_MAC//:/-}
BOOTIF_MAC=${BOOTIF_MAC,,}
KERNEL_PARAMS="initrd=initrd ip=dhcp BOOTIF=${BOOTIF_MAC} root=live:${IMAGE_URL}/${SQUASHFS_IMAGE} rd.live.overlay.overlayfs=1 systemd.wants=sshd.service console=tty0 console=ttyS0,115200n8"
curl -fsS -H "Authorization: Bearer $BSS_TOKEN" "$BSS_URL/bootconfigurations" >"$WORK/bootconfigs.json"
while IFS= read -r existing_uid; do
  [[ -z $existing_uid ]] || curl -fsS -X DELETE -H "Authorization: Bearer $BSS_TOKEN" "$BSS_URL/bootconfigurations/$existing_uid" >/dev/null
done < <(jq -r --arg name "legacy-$NODE_XNAME" --arg node "$NODE_XNAME" --arg mac "$BOOT_MAC" '
  .[]? | select(.metadata.name == $name or ((.spec.hosts // []) | index($node)) or ((.spec.macs // []) | index($mac))) | .metadata.uid // empty
' "$WORK/bootconfigs.json")
jq -nc --arg node "$NODE_XNAME" --arg mac "$BOOT_MAC" --arg base "$IMAGE_URL" --arg params "$KERNEL_PARAMS" \
  '{hosts:[$node],macs:[$mac],kernel:($base+"/vmlinuz"),initrd:($base+"/initrd"),params:$params}' |
  curl -fsS -X POST -H "Authorization: Bearer $BSS_TOKEN" -H 'Content-Type: application/json' --data-binary @- "$BSS_URL/boot/v1/bootparameters" >/dev/null
curl -fsS "$BSS_URL/boot/v1/bootscript?mac=$BOOT_MAC" >"$WORK/bootscript"
grep -Fq "$IMAGE_URL/vmlinuz" "$WORK/bootscript" || fail 'boot-service returned an unexpected boot script'
grep -Fq "$IMAGE_URL/initrd" "$WORK/bootscript" || fail 'boot-service script is missing the initramfs'
grep -Fq "initrd=initrd" "$WORK/bootscript" || fail 'boot-service script is missing UEFI initrd=initrd parameter'
grep -Fq "root=live:$IMAGE_URL/$SQUASHFS_IMAGE" "$WORK/bootscript" || fail 'boot-service script has unexpected root parameters'
cat "$WORK/bootscript"

step 'Prepare temporary DHCP, TFTP and image servers'
chmod 0755 "$WORK"
TFTP_DIR=$(mktemp -d /srv/tftpboot/openchami-pxe.XXXXXXXX)
HTTP_DIR="$WORK/httpboot"
mkdir -p "$HTTP_DIR" "$TFTP_DIR/ipxe-direct/cm"
if [[ -r /opt/clmgr/tftpboot/cm-ipxe-direct-x86_64.efi ]]; then
  IPXE_EFI="cm-ipxe-direct-x86_64.efi"
  cp /opt/clmgr/tftpboot/cm-ipxe-direct-x86_64.efi "$TFTP_DIR/$IPXE_EFI"
  cat >"$TFTP_DIR/ipxe-direct/cm/${BOOT_IP}.ipxe" <<EOF
#!ipxe
echo Chaining to OpenCHAMI boot-service for \${net0/mac}
chain $BSS_URL/boot/v1/bootscript?mac=${BOOT_MAC,,}
EOF
else
  IPXE_EFI="snponly-x86_64.efi"
  kc exec ds/coredhcp -- cat /tftpboot/snponly-x86_64.efi >"$TFTP_DIR/$IPXE_EFI"
  kc exec ds/coredhcp -- cat /tftpboot/config.ipxe >"$TFTP_DIR/config.ipxe"
fi
[[ -s $TFTP_DIR/$IPXE_EFI ]] || fail "could not prepare iPXE bootloader ($IPXE_EFI)"
chmod -R 0755 "$TFTP_DIR"
for image in vmlinuz initrd "$SQUASHFS_IMAGE"; do
  ln -s "$IMAGE_DIR/$image" "$HTTP_DIR/$image"
done
ln -s "$TFTP_DIR/$IPXE_EFI" "$HTTP_DIR/$IPXE_EFI"
export PXE_MAC="$BOOT_MAC" PXE_IP="$BOOT_IP" PXE_SERVER="$SERVER_IP" PXE_EFI="$IPXE_EFI"
export PXE_BOOTSCRIPT="$BSS_URL/boot/v1/bootscript?mac=${BOOT_MAC,,}"
export PXE_HTTP_EFI="$IMAGE_URL/$IPXE_EFI"
perl -0777 -pe 'BEGIN { $count=0 } $count += s~host n2\s*\{.*?\n\s*\}\n\s*host n1\s*\{~"host n2 {\n hardware ethernet $ENV{PXE_MAC};\n fixed-address $ENV{PXE_IP};\n next-server $ENV{PXE_SERVER};\n option root-path \"$ENV{PXE_SERVER}\";\n if exists user-class and option user-class = \"iPXE\" {\n filename \"$ENV{PXE_BOOTSCRIPT}\";\n } elsif substring (option vendor-class-identifier, 0, 10) = \"HTTPClient\" {\n option vendor-class-identifier \"HTTPClient\";\n filename \"$ENV{PXE_HTTP_EFI}\";\n } else {\n filename \"$ENV{PXE_EFI}\";\n }\n }\n host n1 {"~se; END { die "expected exactly one n2 host block\n" unless $count == 1 }' /etc/dhcpd.conf.d/ice.conf >"$WORK/ice.conf"
sed "s|/etc/dhcpd.conf.d/ice.conf|$WORK/ice.conf|" /etc/dhcpd.conf >"$WORK/dhcpd.conf"
cp /var/lib/dhcp/db/dhcpd.leases "$WORK/dhcpd.leases"
dhcpd -t -4 -cf "$WORK/dhcpd.conf" >/dev/null 2>&1 || fail 'temporary DHCP configuration did not validate'
printf 'Prepared temporary DHCP, TFTP, and HTTP boot configuration; existing host files are unchanged.\n'
if [[ $MODE == --prepare ]]; then
  printf 'Preparation succeeded; no DHCP service or power state was changed.\n'
  exit 0
fi

POWER_STATE=$(jq -r '.PowerState' <<<"$SYSTEM")
RESET_PATH=$(jq -er '.Actions["#ComputerSystem.Reset"].target' <<<"$SYSTEM")
if [[ $POWER_STATE != Off ]]; then
  printf '\nNOTE: %s (%s) currently has PowerState=%s.\n' "$NODE_XNAME" "$BMC_HOST" "$POWER_STATE"
  printf 'Continuing will power-cycle it (ForceOff -> On), temporarily swap host DHCP to serve OpenCHAMI PXE/TFTP/HTTP, and boot %s.\n' "$BOOT_IP"
else
  printf '\nThis will temporarily stop host dhcpd and coredhcp, serve OpenCHAMI PXE/TFTP/HTTP for %s (%s), and power on BMC %s.\n' "$NODE_XNAME" "$BOOT_IP" "$BMC_HOST"
fi
printf 'Keep this script running while the node boots; exit or Ctrl-C automatically restores host dhcpd and coredhcp.\n'
read -r -p 'Type BOOT to continue: ' answer
[[ $answer == BOOT ]] || fail 'cancelled'

if [[ $POWER_STATE != Off ]]; then
  step 'Power off the node cleanly before PXE boot'
  curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" -X POST -H 'Content-Type: application/json' \
    -d '{"ResetType":"ForceOff"}' "https://$BMC_HOST$RESET_PATH" >/dev/null
  for attempt in {1..30}; do
    CURRENT_POWER=$(curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" "https://$BMC_HOST$SYSTEM_PATH" | jq -r '.PowerState')
    if [[ $CURRENT_POWER == Off ]]; then
      printf 'Node is now Off (waiting 5s for chassis power settle)...\n'
      sleep 5
      break
    fi
    (( attempt < 30 )) || fail "node did not reach PowerState=Off (still $CURRENT_POWER)"
    sleep 2
  done
fi

(cd "$HTTP_DIR" && exec python3 -u -m http.server "$IMAGE_PORT" --bind "$SERVER_IP") >"$WORK/images.log" 2>&1 &
PIDS+=("$!")
for attempt in {1..20}; do
  if curl -fsSI "$IMAGE_URL/vmlinuz" >/dev/null 2>&1; then break; fi
  if ! kill -0 "${PIDS[-1]}" 2>/dev/null || (( attempt == 20 )); then
    cat "$WORK/images.log" >&2
    fail 'image server did not start'
  fi
  sleep 1
done
systemctl --no-ask-password stop coredhcp
COREDHCP_STOPPED=1
systemctl --no-ask-password stop dhcpd
DHCP_STOPPED=1
for attempt in {1..10}; do
  ss -uln "sport = :69" | grep -q ':69' || break
  sleep 1
done
dnsmasq --conf-file=/dev/null --keep-in-foreground --port=0 --enable-tftp --tftp-root="$TFTP_DIR" --listen-address="$SERVER_IP" --bind-interfaces --log-facility=- >"$WORK/tftp.log" 2>&1 &
PIDS+=("$!")
dhcpd -4 -d -f -cf "$WORK/dhcpd.conf" -pf "$WORK/dhcpd.pid" -lf "$WORK/dhcpd.leases" "$INTERFACE" >"$WORK/dhcpd.log" 2>&1 &
PIDS+=("$!")
sleep 2
if ! kill -0 "${PIDS[-1]}" 2>/dev/null || ! kill -0 "${PIDS[-2]}" 2>/dev/null; then
  cat "$WORK/dhcpd.log" "$WORK/tftp.log" >&2
  fail 'temporary DHCP or TFTP server failed'
fi

: >"$WORK/packets.log"
if command -v tcpdump >/dev/null 2>&1; then
  tcpdump -l -eni "$INTERFACE" "ether host $BOOT_MAC" >"$WORK/packets.log" 2>&1 &
  PIDS+=("$!")
fi

: >"$WORK/sol.log"
if command -v ipmitool >/dev/null 2>&1; then
  IPMI_PASSWORD="$BMC_PASSWORD" ipmitool -I lanplus -H "$BMC_HOST" -U "$BMC_USER" -E sol deactivate >/dev/null 2>&1 || true
  IPMI_PASSWORD="$BMC_PASSWORD" BMC_HOST="$BMC_HOST" BMC_USER="$BMC_USER" SOL_LOG="$WORK/sol.log" python3 -c '
import os, pty, re, select, subprocess
ansi = re.compile(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\x1b[()][AB012]|\x00")
master, slave = pty.openpty()
proc = subprocess.Popen(
    ["ipmitool", "-I", "lanplus", "-H", os.environ["BMC_HOST"], "-U", os.environ["BMC_USER"], "-E", "sol", "activate"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True
)
os.close(slave)
buf = b""
with open(os.environ["SOL_LOG"], "ab", buffering=0) as out:
    while proc.poll() is None:
        r, _, _ = select.select([master], [], [], 1.0)
        if master in r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                clean = ansi.sub(b"", line).strip()
                if clean:
                    out.write(clean + b"\n")
' >/dev/null 2>&1 &
  SOL_PID=$!
else
  SOL_PID=''
fi

step 'Set a one-time PXE boot and power on the node'
curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" -X PATCH -H 'Content-Type: application/json' \
  -d '{"Boot":{"BootSourceOverrideEnabled":"Once","BootSourceOverrideTarget":"Pxe"}}' "https://$BMC_HOST$SYSTEM_PATH" >/dev/null
for on_attempt in {1..10}; do
  curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" -X POST -H 'Content-Type: application/json' \
    -d '{"ResetType":"On"}' "https://$BMC_HOST$RESET_PATH" >/dev/null || true
  sleep 2
  AFTER_ON=$(curl --noproxy '*' -fsSk -u "$BMC_USER:$BMC_PASSWORD" "https://$BMC_HOST$SYSTEM_PATH")
  if [[ $(jq -r '.PowerState' <<<"$AFTER_ON") == On ]]; then
    break
  fi
done
jq -c '{PowerState, BootOverride: .Boot.BootSourceOverrideEnabled, BootTarget: .Boot.BootSourceOverrideTarget}' <<<"$AFTER_ON"
printf '\nPower-on confirmed. Watching live SOL console + PXE boot stages (timeout: %ss)...\n' "${PXE_TIMEOUT:-600}"

PXE_TIMEOUT=${PXE_TIMEOUT:-600}
PXE_START=$SECONDS
SEEN_L2=0
SEEN_DHCP=0
SEEN_TFTP_EFI=0
SEEN_TFTP_CFG=0
SEEN_BOOTSCRIPT=0
SEEN_KERNEL=0
SEEN_INITRD=0
SEEN_SQUASHFS=0
SEEN_PING=0
SOL_PRINTED=0
BOOT_FORWARD_LINES=$(wc -l <"$WORK/boot-service-forward.log" 2>/dev/null || echo 0)

while (( SECONDS - PXE_START < PXE_TIMEOUT )); do
  ELAPSED=$(( SECONDS - PXE_START ))
  SOL_TOTAL=$(wc -l <"$WORK/sol.log" 2>/dev/null || echo 0)
  if (( SOL_TOTAL > SOL_PRINTED )); then
    sed -n "$((SOL_PRINTED + 1)),${SOL_TOTAL}p" "$WORK/sol.log" | while IFS= read -r sline; do
      printf '[%3ds] [SOL] %s\n' "$ELAPSED" "$sline"
    done
    SOL_PRINTED=$SOL_TOTAL
  fi
  if (( ! SEEN_L2 )) && grep -Fq "$BOOT_MAC" "$WORK/packets.log" 2>/dev/null; then
    printf '[%3ds] [L2] First Ethernet frame seen on %s from %s: %s\n' "$ELAPSED" "$INTERFACE" "$BOOT_MAC" "$(grep -Fm1 "$BOOT_MAC" "$WORK/packets.log")"
    SEEN_L2=1
  fi
  if (( ! SEEN_DHCP )) && grep -Fq "DHCPACK on $BOOT_IP" "$WORK/dhcpd.log" 2>/dev/null; then
    printf '[%3ds] [1/5] DHCP: leased %s to %s\n' "$ELAPSED" "$BOOT_IP" "$BOOT_MAC"
    SEEN_DHCP=1
  fi
  if (( ! SEEN_TFTP_EFI )) && grep -Eq "sent .*(cm-ipxe-direct-x86_64|snponly-x86_64)\.efi" "$WORK/tftp.log" 2>/dev/null; then
    printf '[%3ds] [2/5] TFTP: UEFI firmware downloaded iPXE bootloader (%s)\n' "$ELAPSED" "$IPXE_EFI"
    SEEN_TFTP_EFI=1
  fi
  if (( ! SEEN_TFTP_CFG )) && grep -Eq "sent .*(${BOOT_IP//./\\.}|config)\.ipxe" "$WORK/tftp.log" 2>/dev/null; then
    printf '[%3ds] [2/5] TFTP: iPXE downloaded OpenCHAMI chain script\n' "$ELAPSED"
    SEEN_TFTP_CFG=1
  fi
  CURRENT_FORWARD_LINES=$(wc -l <"$WORK/boot-service-forward.log" 2>/dev/null || echo 0)
  if (( ! SEEN_BOOTSCRIPT && CURRENT_FORWARD_LINES > BOOT_FORWARD_LINES )); then
    printf '[%3ds] [3/5] OpenCHAMI boot-service: served iPXE bootscript for %s\n' "$ELAPSED" "$NODE_XNAME"
    SEEN_BOOTSCRIPT=1
  fi
  if (( ! SEEN_KERNEL )) && grep -Eq '"GET /vmlinuz HTTP/1\.[01]" 200' "$WORK/images.log" 2>/dev/null; then
    printf '[%3ds] [4/5] HTTP: iPXE downloaded Linux kernel (vmlinuz)\n' "$ELAPSED"
    SEEN_KERNEL=1
  fi
  if (( ! SEEN_INITRD )) && grep -Eq '"GET /initrd HTTP/1\.[01]" 200' "$WORK/images.log" 2>/dev/null; then
    printf '[%3ds] [4/5] HTTP: iPXE downloaded initramfs (initrd)\n' "$ELAPSED"
    SEEN_INITRD=1
  fi
  if (( ! SEEN_SQUASHFS )) && grep -Eq "\"GET /${SQUASHFS_IMAGE//./\\.} HTTP/1\\.[01]\" 200" "$WORK/images.log" 2>/dev/null; then
    printf '[%3ds] [4/5] HTTP: Linux initramfs downloaded SLES15 rootfs (%s)\n' "$ELAPSED" "$SQUASHFS_IMAGE"
    SEEN_SQUASHFS=1
  fi
  if (( SEEN_SQUASHFS )); then
    SSH_BANNER=$(bash -c "exec 3<>/dev/tcp/$BOOT_IP/22 && IFS= read -r -t 2 line <&3 && printf '%s\n' \"\$line\"" 2>/dev/null || true)
    if [[ $SSH_BANNER == SSH-2.0* ]]; then
      printf '[%3ds] [5/5] OS UP: %s (%s) booted SLES15 into RAM! SSH banner: %s\n' "$ELAPSED" "$NODE_XNAME" "$BOOT_IP" "${SSH_BANNER%%$'\r'*}"
      printf '\nSUCCESS: OpenCHAMI PXE boot completed! Restoring host DHCP services (node stays up at %s).\n' "$BOOT_IP"
      exit 0
    elif (( ! SEEN_PING )) && ping -c 1 -W 1 "$BOOT_IP" >/dev/null 2>&1; then
      printf '[%3ds] [5/5] Linux network up (ping %s OK), waiting for rootfs switch & SSH...\n' "$ELAPSED" "$BOOT_IP"
      SEEN_PING=1
    fi
  fi
  for pid in "${PIDS[@]}"; do
    if [[ -n $pid ]] && ! kill -0 "$pid" 2>/dev/null; then
      cat "$WORK/dhcpd.log" "$WORK/tftp.log" "$WORK/images.log" "$WORK/boot-service-forward.log" >&2 || true
      fail 'a helper process exited unexpectedly'
    fi
  done
  sleep 2
done
printf '\n--- Diagnostic logs before timeout ---\n' >&2
for log in sol.log packets.log dhcpd.log tftp.log images.log boot-service-forward.log; do
  if [[ -s "$WORK/$log" ]]; then
    printf '=== %s ===\n' "$log" >&2
    tail -n 30 "$WORK/$log" >&2
  fi
done
fail "PXE test timed out after ${PXE_TIMEOUT}s"
