#!/usr/bin/env bash
# LAN_MODE=private: gives the simulators a LAN of their own (deploy/private-lan.sh) on the aarch64
# hypervisor ($HOST, its router and DHCP server) and the x86 one ($X86_HV, if any), joined by a
# VXLAN over the hypervisors' own network. Run after make prepare-arm/prepare-x86 and before make
# deploy. Idempotent.
#
# Whatever should reach the simulators directly (the cluster's nodes) must route PRIVATE_LAN_CIDR to
# the aarch64 hypervisor, and be in PRIVATE_LAN_NO_NAT (default: the aarch64 hypervisor's subnet);
# everything else sees the simulators NATed behind it. On AWS: a VPC route for PRIVATE_LAN_CIDR to
# the aarch64 instance, with its source/destination check off, and UDP 4789 open between the two.
set -euo pipefail

config=${CONFIG:-}
while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            [ $# -ge 2 ] || { echo "--config needs a file" >&2; exit 2; }
            config=$2
            shift 2
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

here="$(cd "$(dirname "$0")" && pwd)"
default_config="${XDG_CONFIG_HOME:-$HOME/.config}/dpusimaas/machines.env"
if [ -n "$config" ]; then
    # shellcheck disable=SC1090
    . "$config"
elif [ -f "$default_config" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$default_config"
fi

HOST=${HOST:?the aarch64 hypervisor (ssh target)}
X86_HV=${X86_HV:-}
X86_HV_ADDR=${X86_HV_ADDR:-}
PRIVATE_LAN_CIDR=${PRIVATE_LAN_CIDR:-192.168.200.0/24}
PRIVATE_LAN_VNI=${PRIVATE_LAN_VNI:-4242}
PRIVATE_LAN_NO_NAT=${PRIVATE_LAN_NO_NAT:-}

remote_lan() {
    local target=$1
    shift
    local remote_env
    printf -v remote_env '%q ' "$@"
    # shellcheck disable=SC2029
    ssh "$target" "$remote_env bash -s" < "$here/private-lan.sh"
}

source_address() {
    # shellcheck disable=SC2029
    ssh "$1" "ip -4 -o route get $2" | sed -n 's/.* src \([^ ]*\).*/\1/p'
}

if [ -z "$X86_HV" ]; then
    remote_lan "$HOST" ROLE=gateway BRIDGE=mgmt-br CIDR="$PRIVATE_LAN_CIDR" VNI="$PRIVATE_LAN_VNI" \
        NO_NAT="$PRIVATE_LAN_NO_NAT"
    exit 0
fi

# The hypervisors' addresses on their own network: the x86 one's as dpusimaas reaches it, and the
# aarch64 one's toward that.
x86_addr=${X86_HV_ADDR:-$(source_address "$X86_HV" 1.1.1.1)}
[ -n "$x86_addr" ] || { echo "can't tell $X86_HV's address; set X86_HV_ADDR" >&2; exit 1; }
arm_addr=$(source_address "$HOST" "$x86_addr")
[ -n "$arm_addr" ] || { echo "$HOST has no route to $x86_addr" >&2; exit 1; }
echo "VXLAN between $HOST ($arm_addr) and $X86_HV ($x86_addr)"

remote_lan "$HOST" ROLE=gateway BRIDGE=mgmt-br CIDR="$PRIVATE_LAN_CIDR" VNI="$PRIVATE_LAN_VNI" \
    LOCAL="$arm_addr" PEER="$x86_addr" NO_NAT="$PRIVATE_LAN_NO_NAT"
remote_lan "$X86_HV" ROLE=member BRIDGE=br0 CIDR="$PRIVATE_LAN_CIDR" VNI="$PRIVATE_LAN_VNI" \
    LOCAL="$x86_addr" PEER="$arm_addr"

gateway=${PRIVATE_LAN_CIDR%.0/24}.1
# shellcheck disable=SC2029
ssh "$X86_HV" "ping -c 3 -W 2 $gateway >/dev/null" ||
    { echo "$X86_HV can't reach the gateway $gateway over the VXLAN (is UDP 4789 open?)" >&2; exit 1; }
echo "The private LAN $PRIVATE_LAN_CIDR is up on $HOST and $X86_HV"
