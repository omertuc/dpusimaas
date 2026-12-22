#!/usr/bin/env bash
# Run on a simulator hypervisor with private management and hosted kubeconfigs.
# Select test addresses only from the dedicated manual HBN pool with no other
# workloads on its host-facing links. This does not attach a PCIe host guest.
set -euo pipefail
[[ $# == 2 && $1 != "$2" && $1 =~ ^dpu-node-[a-z0-9-]+$ && $2 =~ ^dpu-node-[a-z0-9-]+$ ]] || {
  echo 'Usage: run-manual-hbn-traffic.sh NODE_A NODE_B' >&2; exit 2;
}
: "${MANAGEMENT_KUBECONFIG:?}"
: "${KUBECONFIG:?hosted kubeconfig}"
a=$1 b=$2
probe=$(dirname -- "${BASH_SOURCE[0]}")/check-hbn-traffic.sh
[[ -x $probe ]]
hosted_names=$(oc --kubeconfig "$MANAGEMENT_KUBECONFIG" --request-timeout=10s -n dpf-operator-system get dpu -o json |
  jq -cer --arg a "$a" --arg b "$b" '
    .items as $dpus |
    [$a,$b] | map(. as $n |
      [$dpus[] | select(.spec.dpuNodeName == $n and .status.phase == "Ready"
        and any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .metadata.name]
      | select(length == 1) | .[0]) | select(length == 2) | @tsv
  ')
read -r a b <<< "$hosted_names"
oc --request-timeout=10s get nodes "$a" "$b" -o json | jq -e '
  .items | length == 2 and all(.[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))
' >/dev/null
inventory=$(oc --request-timeout=10s get cidrpools.nv-ipam.nvidia.com -A -o json | jq -ce '
  [.items[]|select(.metadata.name=="zt-pool1")]|select(length==1)|.[0].status.allocations
')
readarray -t args < <(python3 - "$a" "$b" "$inventory" <<'PY'
import ipaddress
import json
import sys

allocations = json.loads(sys.argv[3])
for node in sys.argv[1:3]:
    rows = [row for row in allocations if row['nodeName'] == node]
    assert len(rows) == 1, 'expected one HBN pool allocation for ' + node
    prefix = ipaddress.IPv4Network(rows[0]['prefix'])
    gateway = ipaddress.IPv4Address(rows[0]['gateway'])
    assert prefix.prefixlen == 29 and gateway == prefix.network_address + 2
    print(node)
    print(f'{prefix.network_address + 3}/{prefix.prefixlen}')
    print(gateway)
PY
)
[[ ${#args[@]} == 6 ]]
exec "$probe" "${args[@]}"
