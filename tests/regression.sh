#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/../debian13-nftables-settings.sh"
STATE_DIR=$(mktemp -d)
trap 'rm -rf -- "$STATE_DIR"' EXIT
PORTS_FILE="$STATE_DIR/ports.conf"
FORWARDS_FILE="$STATE_DIR/forwards.conf"
NFT_CONFIG="$STATE_DIR/nftables.conf"
ensure_ready() { :; }
current_ssh_ports() { echo 2222; }
systemctl() { :; }
configure_nftables_service_override() { :; }
nft() {
  case "$1" in
    list) return 1 ;;
    -c) [[ ${failure:-} != check ]] ;;
    -f) [[ ${failure:-} != apply ]] ;;
    *) return 1 ;;
  esac
}
reject() {
  if ( "$@" ) 2>/dev/null; then
    echo "Unexpected success: $*" >&2
    exit 1
  fi
}
reject parse_port_list '80,'
reject parse_port_list '8 0'
reject parse_port_list $'80\n443'
reject parse_port_list '100-99'
printf 'tcp 2222' > "$PORTS_FILE"
printf 'tcp 2222 eth0 10.1.1.2 80 web' > "$FORWARDS_FILE"
load_ports
load_forwards
[[ ${PORTS[0]} == 'tcp 2222' && ${#FORWARDS[@]} == 1 ]]
reject apply_settings
[[ ! -e "$NFT_CONFIG" ]]
printf 'udp 2222 eth0 10.1.1.2 80 web' > "$FORWARDS_FILE"
cmd_open '80-82,081,53/udp'
grep -qF 'udp dport 2222 dnat ip to 10.1.1.2:80' "$NFT_CONFIG"
[[ ${#PORTS[@]} == 5 ]]
reject cmd_close 2222
cmd_close '80-83,53/udp'
[[ ${PORTS[*]} == 'tcp 2222' ]]
cp "$NFT_CONFIG" "$STATE_DIR/original"
for failure in check apply; do
  reject cmd_open 443
  cmp "$NFT_CONFIG" "$STATE_DIR/original"
  [[ $(<"$PORTS_FILE") == 'tcp 2222' ]]
done
echo OK
