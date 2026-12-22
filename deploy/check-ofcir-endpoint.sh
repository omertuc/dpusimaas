#!/usr/bin/env bash
# Run on the relevant data-plane host or in the simulator lease namespace.
# Proves DNS and CA/hostname-verified HTTPS over the expected interface, not
# reachability through CI's kubeconfig proxy. Sends no credentials.
set -euo pipefail
if (($# != 5)); then
  echo "Usage: $0 api|bfb HOST PORT CA_FILE EXPECTED_INTERFACE" >&2
  exit 2
fi
service=$1 host=$2 port=$3 ca=$4 iface=$5
[[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]]
[[ -s $ca && $iface =~ ^[A-Za-z0-9_.-]+$ ]]
case $service in
  api) path=/readyz ;;
  bfb) path=/v2/ ;;
  *) echo 'Unknown endpoint type' >&2; exit 2 ;;
esac
resolved=$(timeout 8 getent ahostsv4 "$host") || { echo "$service: IPv4 DNS lookup failed" >&2; exit 1; }
mapfile -t addresses < <(awk '{print $1}' <<< "$resolved" | sort -u)
# Check each answer so a stale or unintended DNS record cannot pass by luck.
((${#addresses[@]} >= 1 && ${#addresses[@]} <= 4)) || { echo "$service: unexpected IPv4 answer count" >&2; exit 1; }
empty_ca_dir=$(mktemp -d)
trap 'rmdir -- "$empty_ca_dir"' EXIT
ready=0
for addr in "${addresses[@]}"; do
  [[ $addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
  if ! ip -j route get "$addr" | jq -e --arg dev "$iface" 'length == 1 and .[0].dev == $dev' >/dev/null; then
    echo "$service: route does not use expected interface" >&2
    exit 1
  fi
  if ! status=$(curl --disable --silent --noproxy '*' --proto '=https' --cacert "$ca" --capath "$empty_ca_dir" \
      --connect-timeout 5 --max-time 8 --resolve "$host:$port:$addr" --output /dev/null \
      --write-out '%{response_code}' "https://$host:$port$path"); then
    echo "$service: verified HTTPS connection failed" >&2
    exit 1
  fi
  case "$status" in
    200) ((ready+=1)) ;;
    401|403) ;;  # Verified connection; does not prove readiness or authorization.
    *) echo "$service: unexpected HTTP status $status" >&2; exit 1 ;;
  esac
done
printf '%s: verified HTTPS on all %d expected route(s); anonymous HTTP 200 on %d\n' "$service" "${#addresses[@]}" "$ready"
