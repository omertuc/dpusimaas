#!/usr/bin/env bash
# shellcheck disable=SC2016 # Expand variables in the remote shells, not locally.
# On the simulator Arm host, use the hosted cluster's KUBECONFIG to test
# HTTP between two DPU guests. Each endpoint uses only the orphan wire end
# of the simulated host-PF representor; it has no management interface.
set -euo pipefail

if (($# != 6)); then
  echo "Usage: $0 NODE_A HOST_A_CIDR HBN_A_GATEWAY NODE_B HOST_B_CIDR HBN_B_GATEWAY" >&2
  exit 2
fi
: "${KUBECONFIG:?use the hosted DPU cluster kubeconfig}"
a=$1 a_cidr=$2 a_gw=$3 b=$4 b_cidr=$5 b_gw=$6
[[ $a =~ ^[a-z0-9][a-z0-9.-]*$ && $b =~ ^[a-z0-9][a-z0-9.-]*$ && $a != "$b" ]]
python3 - "$a_cidr" "$a_gw" "$b_cidr" "$b_gw" <<'PY'
import ipaddress as ip
import sys
ips = [ip.IPv4Interface(sys.argv[i]) for i in (1, 3)]
assert not ips[0].network.overlaps(ips[1].network), 'HBN endpoints need distinct routed subnets'
for host, gw in zip(ips, (ip.IPv4Address(sys.argv[2]), ip.IPv4Address(sys.argv[4]))):
    assert gw in host.network and host.ip != gw, 'gateway must be local to each workload'
    assert all(x not in (host.network.network_address, host.network.broadcast_address) for x in (host.ip, gw))
PY

a_ip=${a_cidr%/*} b_ip=${b_cidr%/*}
ns="hbn-probe-${BASHPID}"
wire=pf0hpf-w
port=18080
servers=() prepared=()
host() {
  local node=$1; shift
  # The chroot alone does not enter the host mount namespace. Named network
  # namespaces must survive across debug pods, not live under a pod's mounts.
  oc debug --quiet --namespace=default --to-namespace=default "node/$node" -- chroot /host nsenter -t 1 -m -n -- "$@"
}
cleanup() {
  local status=$? pid node
  for pid in "${servers[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${servers[@]}"; do wait "$pid" 2>/dev/null || true; done
  for node in "${prepared[@]}"; do
    if ! timeout 35 bash -c 'host_cleanup "$@"' -- "$node" "$ns" "$wire"; then
      echo "Could not remove the HBN probe from $node" >&2
      status=1
    fi
  done
  return "$status"
}
# Launch through a child shell so cleanup remains bounded even if a node goes away.
host_cleanup() {
  host "$1" bash -euc '
    if ip netns list | awk "{print \$1}" | grep -Fxq -- "$1"; then
      if ip -n "$1" link show dev "$2" >/dev/null 2>&1; then
        ip -n "$1" addr flush dev "$2"
        ip -n "$1" link set "$2" netns 1
      fi
      ip netns del "$1"
    fi
  ' -- "$2" "$3"
}
export -f host host_cleanup
trap 'cleanup; exit $?' EXIT

prepare() {
  local node=$1 local_cidr=$2 gateway=$3 remote_ip=$4
  host "$node" bash -euc '
    ns=$1 wire=$2 cidr=$3 gw=$4 remote_ip=$5
    # Never detach a real host-facing link or steal it from another probe.
    link=$(ip -o link show dev "$wire")
    [[ $link != *" master "* ]]
    ip -d link show dev "$wire" | grep -qw veth
    [[ -z $(ip -o -4 addr show dev "$wire") ]]
    ip netns add "$ns"
    ip link set "$wire" netns "$ns"
    ip -n "$ns" link set lo up
    ip -n "$ns" addr add "$cidr" dev "$wire"
    ip -n "$ns" link set "$wire" up
    ip -n "$ns" route add "$remote_ip/32" via "$gw" dev "$wire"
    [[ -z $(ip -n "$ns" route show default) ]]
    ip -n "$ns" route get "$remote_ip" | grep -Fq "via $gw dev $wire"
  ' -- "$ns" "$wire" "$local_cidr" "$gateway" "$remote_ip"
}

# Serve a unique body at each endpoint. The listener binds the host-PF-side
# IP inside its isolated namespace, not any address on the DPU host.
server_code='IFS= read -r -t 5 request; [[ $request == GET\ /* ]]; while IFS= read -r -t 5 header && [[ $header != $'\''\r'\'' ]]; do :; done; printf "HTTP/1.1 200 OK\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s" "${#1}" "$1"'
start_server() {
  local node=$1 addr=$2 body=$3
  host "$node" timeout 210 ip netns exec "$ns" systemd-socket-activate \
    --inetd --accept --listen "$addr:$port" bash -euc "$server_code" -- "$body" &
  servers+=("$!")
}

sample() {
  host "$1" bash -euc '
    ip -n "$1" -s link show dev "$2" | awk '\''
      /RX:/ { getline; rx=$2 }
      /TX:/ { getline; tx=$2 }
      END { if (rx !~ /^[0-9]+$/ || tx !~ /^[0-9]+$/) exit 1; print rx, tx }
    '\''
  ' -- "$ns" "$wire"
}

traffic() {
  host "$1" bash -euc '
    ns=$1 wire=$2 url=$3 expected=$4
    query() { ip netns exec "$ns" curl -4 --noproxy "*" --interface "$wire" --fail --silent --max-time 3 "$url"; }
    connected=false
    for _ in {1..12}; do
      if got=$(query) && [[ $got == "$expected" ]]; then connected=true; break; fi
      sleep 2
    done
    if [[ $connected != true ]]; then
      echo "No HTTP response from the opposite HBN test endpoint." >&2
      ip -n "$ns" neigh show dev "$wire" >&2
      ip -n "$ns" route show dev "$wire" >&2
      exit 1
    fi
    for _ in {1..12}; do
      got=$(query)
      [[ $got == "$expected" ]]
    done
    echo "12/12 HTTP replies from the isolated HBN endpoint"
  ' -- "$ns" "$wire" "http://$2:$port/" "$3"
}

prepared+=("$a")
prepare "$a" "$a_cidr" "$a_gw" "$b_ip"
prepared+=("$b")
prepare "$b" "$b_cidr" "$b_gw" "$a_ip"
echo 'Both isolated HBN network namespaces are configured.'
start_server "$a" "$a_ip" hbn-endpoint-a
start_server "$b" "$b_ip" hbn-endpoint-b
read -r a_rx0 a_tx0 <<< "$(sample "$a")"
read -r b_rx0 b_tx0 <<< "$(sample "$b")"
traffic "$a" "$b_ip" hbn-endpoint-b
traffic "$b" "$a_ip" hbn-endpoint-a
read -r a_rx1 a_tx1 <<< "$(sample "$a")"
read -r b_rx1 b_tx1 <<< "$(sample "$b")"
((a_rx1 > a_rx0 && a_tx1 > a_tx0 && b_rx1 > b_rx0 && b_tx1 > b_tx0))
printf 'PASS: isolated bidirectional HTTP through HBN; endpoint counters A RX %d→%d TX %d→%d, B RX %d→%d TX %d→%d\n' \
  "$a_rx0" "$a_rx1" "$a_tx0" "$a_tx1" "$b_rx0" "$b_rx1" "$b_tx0" "$b_tx1"
