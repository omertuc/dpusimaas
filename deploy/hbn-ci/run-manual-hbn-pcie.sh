#!/usr/bin/env bash
# Disposable x86 KVM guests -> separate QEMU NIC wires -> two live HBN DPUs.
# Only the wire relay's framing is tunneled; no guest IP forwarding exists
# outside HBN. No new AWS instance or security-group rule is needed.
set -euo pipefail
umask 077
[[ $# == 5 && $4 =~ ^dpu-node-[a-z0-9-]+$ && $5 =~ ^dpu-node-[a-z0-9-]+$ && $4 != "$5" ]] || {
  echo "Usage: $0 MANUAL_ARM_DIR PATCHED_QEMU KERNEL HOSTED_DPU_NODE_A HOSTED_DPU_NODE_B" >&2; exit 2;
}
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
w=$(realpath -e -- "$1") qemu=$2 kernel=$3
nodes=("$4" "$5")
arm=$(awk -F= '$1=="ARM_PUBLIC_IP"{print $2}' "$w/dpf-sim-hypervisors.env")
[[ $arm =~ ^[0-9.]+$ && -x $qemu ]]
opts=(-i "$w/dpf-sim-ssh-key" -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$w/diagnostic-known-hosts" -o BatchMode=yes -o ConnectTimeout=6)
t=$(mktemp -d)
unit=awsim-pcie-wire-$(basename "$t" | tr -cd 'a-zA-Z0-9-')
ctl=$t/arm
probe_a='' probe_b=''
arm_cmd() { ssh "${opts[@]}" -o "ControlPath=$ctl" "root@$arm" "$@"; }
remote() {
  local command; printf -v command '%q ' bash -s -- "${nodes[@]}" "$@"
  arm_cmd "$command" <<'REMOTE'
set -euo pipefail
export KUBECONFIG=/root/dpf-installer-run/dpf-installer/generated/dpf-hosted.kubeconfig
node_a=$1 node_b=$2 mode=$3 unit=$4; shift 4
[[ $unit =~ ^awsim-pcie-wire-[a-zA-Z0-9-]+$ ]]
for node in "$node_a" "$node_b"; do
  if [[ $mode == cleanup ]]; then
    timeout 18 oc debug --quiet --namespace=default --to-namespace=default node/"$node" -- chroot /host nsenter -t 1 -m -n -- bash -ec '
      if [[ -e /run/$1.py ]]; then
        journalctl -u "$1.service" -n 18 --no-pager | grep -E "Ethernet wire:|TimeoutError|ValueError" || true
        if systemctl is-active --quiet "$1.service"; then systemctl stop "$1.service"; fi
        ip link set pf0hpf-w down
        rm -f -- "/run/$1.py"
      fi
    ' -- "$unit"
    continue
  fi
  payload=$1
  dpu=$(oc --request-timeout=8s get node "$node" -o json | jq -er '
    select(any(.status.conditions[]?; .type=="Ready" and .status=="True")) |
    .status.addresses[]|select(.type=="InternalIP")|.address
  ')
  allocation=$(oc --request-timeout=8s get cidrpools.nv-ipam.nvidia.com -A -o json |
    jq -ce --arg node "$node" '[.items[]|select(.metadata.name=="zt-pool1")|.status.allocations[]|select(.nodeName==$node)]|select(length==1)|.[0]')
  endpoint=$(python3 - "$allocation" <<'PY'
import ipaddress, json, sys
allocation = json.loads(sys.argv[1]); subnet = ipaddress.IPv4Network(allocation['prefix'])
gateway = ipaddress.IPv4Address(allocation['gateway'])
assert subnet.prefixlen == 29 and gateway == subnet.network_address + 2
print(f'{subnet.network_address + 3}/{subnet.prefixlen} {gateway}')
PY
  )
  peer=$(ip -o route get "$dpu" | awk '{for(i=1;i<NF;i++)if($i=="src") print $(i+1)}')
  [[ $dpu =~ ^192\.168\.200\.[0-9]+$ && $peer == 192.168.200.1 ]]
  printf 'Checking relay prerequisites on %s\n' "$node" >&2
  timeout 65 oc debug --quiet --namespace=default --to-namespace=default node/"$node" -- chroot /host nsenter -t 1 -m -n -- bash -euc '
    unit=$1 dpu=$2 peer=$3 payload=$4
    die() { printf "PCIe relay preflight: %s\n" "$1" >&2; exit 1; }
    for tool in ovs-vsctl ovs-ofctl ip systemd-run ss /usr/bin/python3; do
      command -v "$tool" >/dev/null || die "required host tool missing: $tool"
    done
    p=$(ovs-vsctl --timeout=5 get Interface rep0-0 ofport) || die "representor rep0-0 unavailable"
    [[ $p =~ ^[1-9][0-9]*$ ]] || die "representor rep0-0 has no valid OVS port"
    # DPU Ready can precede OVS flow reconciliation; verify the actual inlet
    # flow before bringing up the otherwise-isolated end of the veth.
    matched=false
    for _ in {1..10}; do
      f=$(timeout 4 ovs-ofctl dump-flows br-sfc) || die "cannot read br-sfc flows"
      if grep -Eq "in_port=${p}([ ,]|$)" <<< "$f"; then matched=true; break; fi
      sleep 2
    done
    [[ $matched == true ]] || die "br-sfc has no ingress flow for rep0-0 (ofport $p)"
    link=$(ip -o link show dev pf0hpf-w) || die "host wire pf0hpf-w is missing"
    [[ $link != *" master "* && $link != *",UP,"* ]] || die "host wire is already up or attached to a bridge"
    [[ -z $(ip -o -4 addr show dev pf0hpf-w) ]] || die "host wire unexpectedly has an IPv4 address"
    umask 077
    printf %s "$payload" | base64 -d > "/run/$unit.py"
    ip link set pf0hpf-w up || die "cannot bring up host wire"
    systemd-run --quiet --unit "$unit" --property=RuntimeMaxSec=280 /usr/bin/python3 "/run/$unit.py" --bind "$dpu" --peer "$peer" --seconds 220 || die "cannot start relay service"
    for _ in {1..12}; do
      listeners=$(ss -H -ltn "sport = :16660")
      if grep -Fq "$dpu:16660" <<< "$listeners"; then exit 0; fi
      if systemctl is-failed --quiet "$unit.service"; then die "relay service exited before listening"; fi
      sleep 1
    done
    die "relay service did not bind the expected port"
  ' -- "$unit" "$dpu" "$peer" "$payload"
  printf '%s %s\n' "$dpu" "$endpoint"
done
REMOTE
}
cleanup() {
  local rc=$? cleanup_rc=0
  for p in "$probe_a" "$probe_b"; do [[ -z $p ]] || kill "$p" 2>/dev/null || true; done
  for p in "$probe_a" "$probe_b"; do [[ -z $p ]] || wait "$p" 2>/dev/null || true; done
  remote cleanup "$unit" || cleanup_rc=1
  ssh "${opts[@]}" -S "$ctl" -O exit "root@$arm" >/dev/null 2>&1 || true
  rm -rf -- "$t"
  if ((cleanup_rc)); then exit 1; fi
  exit "$rc"
}
exec 9>"$w/pcie-hbn.lock"
flock -n 9
ssh "${opts[@]}" -o "ControlPath=$ctl" -o ExitOnForwardFailure=yes -MNf "root@$arm"
trap cleanup EXIT
payload=$(base64 -w0 "$root/hbn-pcie-wire.py")
links=$(remote setup "$unit" "$payload")
mapfile -t dep <<< "$links"
[[ ${#dep[@]} == 2 ]]
read -r dpu_a cidr_a gw_a <<< "${dep[0]}"
read -r dpu_b cidr_b gw_b <<< "${dep[1]}"
[[ $dpu_a =~ ^192\.168\.200\.[0-9]+$ && $dpu_b =~ ^192\.168\.200\.[0-9]+$ && $dpu_a != "$dpu_b" ]]
ssh "${opts[@]}" -S "$ctl" -O forward -o ExitOnForwardFailure=yes \
  -L "127.0.0.1:16661:$dpu_a:16660" -L "127.0.0.1:16662:$dpu_b:16660" "root@$arm"
"$root/check-zero-trust-host-driver.sh" "$qemu" "$kernel" 16661 "$cidr_a" "$gw_a" "${cidr_b%/*}" host-a host-b > "$t/a.log" 2>&1 & probe_a=$!
"$root/check-zero-trust-host-driver.sh" "$qemu" "$kernel" 16662 "$cidr_b" "$gw_b" "${cidr_a%/*}" host-b host-a > "$t/b.log" 2>&1 & probe_b=$!
rc=0
wait "$probe_a" || rc=1; probe_a=''
wait "$probe_b" || rc=1; probe_b=''
for side in a b; do
  printf 'Host %s:\n' "$side"
  grep -Ei 'bound|TRAFFIC_PASS|error|FAILED|timed out|No valid HTTP|refused|invalid|listen|eth0' "$t/$side.log" | tail -25 || true
done
((rc == 0))
