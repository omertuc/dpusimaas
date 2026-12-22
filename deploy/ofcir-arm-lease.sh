#!/usr/bin/env bash
# Independent Assisted Arm lease for a job that already owns an OFCIR x86 lease.
# Use a job-private state directory, or a flat file prefix for Prow SHARED_DIR.
# Never overwrite the stock x86 shared files.
set -euo pipefail
umask 077
[[ $# == 1 && ( $1 == acquire || $1 == release ) ]] || { echo 'Usage: ofcir-arm-lease.sh acquire|release' >&2; exit 2; }
: "${OFCIR_ARM_STATE:?private, job-specific state directory}"
: "${OFCIR_ARM_OWNER:?unique request name, e.g. job-name/build-id-dpf-arm}"
: "${OFCIR_TOKEN_FILE:?file containing the broker token}"
url=${OFCIR_URL:-https://ofcir.apps-int.master.ci.devcluster.openshift.com/v1/ofcir}
state=$OFCIR_ARM_STATE
owner=$OFCIR_ARM_OWNER
[[ $url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/v1/ofcir$ && $owner =~ ^[A-Za-z0-9._/-]{1,200}$ ]]
if [[ ${OFCIR_ARM_FLAT_STATE:-false} == true ]]; then
  [[ -d $(dirname -- "$state") ]]
  state=${state}-
else
  install -d -m 0700 -- "$state"
  state=${state}/
fi
exec 9>"${state}lock"
flock -n 9

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
token=$(<"$OFCIR_TOKEN_FILE")
[[ $token =~ ^[[:graph:]]+$ ]]
printf 'X-OFCIRTOKEN: %s\n' "$token" > "$scratch/headers"
unset token
curl_options=(--disable --silent --noproxy '*' --proto '=https' --connect-timeout 5
  --max-time 60 --output "$scratch/body" --write-out '%{response_code}')
if [[ -n ${OFCIR_CA_FILE:-} ]]; then
  [[ -s $OFCIR_CA_FILE ]]
  mkdir "$scratch/empty-ca-dir"
  curl_options+=(--cacert "$OFCIR_CA_FILE" --capath "$scratch/empty-ca-dir")
fi
request() {
  local code rc
  if code=$(curl "${curl_options[@]}" --header "@$scratch/headers" "$@"); then
    printf '%s' "$code"
  else
    rc=$?
    printf 'OFCIR Arm: curl transport exit %d\n' "$rc" >&2
    return "$rc"
  fi
}
write_state() {
  # This file contains only explicitly selected, non-credential fields.
  printf '%s\n' "$2" > "${state}$1.tmp"
  mv -f -- "${state}$1.tmp" "${state}$1"
}
valid_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; }
fail() { printf 'OFCIR Arm: %s\n' "$*" >&2; exit 1; }

if [[ $1 == release ]]; then
  if [[ ! -e ${state}requested ]]; then
    echo 'OFCIR Arm: no acquisition was attempted'
    exit 0
  fi
  [[ $(<"${state}requested") == "$owner" ]] || fail 'request owner does not match saved state'
  if [[ -e ${state}released ]]; then
    echo 'OFCIR Arm: previously released'
    exit 0
  fi
  [[ -s ${state}id ]] || fail 'acquisition outcome unknown; reconcile by requester with the broker'
  id=$(<"${state}id")
  valid_id "$id" || fail 'invalid saved lease ID'
  code=$(request --request DELETE --get --data-urlencode "name=$owner" --data-urlencode 'rv=99' "$url/$id") ||
    fail 'release transport failed; lease state retained'
  [[ $code == 200 || $code == 202 || $code == 204 ]] || fail "release returned HTTP $code; lease state retained"
  write_state released "$code"
  echo 'OFCIR Arm: release accepted'
  exit 0
fi

[[ ! -e ${state}requested ]] || fail 'request already attempted; refusing a duplicate'
# A credential-free HEAD proves TLS and the hostname before creating any
# allocation state. An HTTP error still establishes the TLS connection;
# never follow redirects or send the broker token during this probe.
if tls_code=$(curl "${curl_options[@]}" --max-time 15 --head "$url"); then
  [[ $tls_code =~ ^[1-5][0-9]{2}$ ]] || fail 'broker TLS preflight did not receive HTTP; no acquisition attempted'
else
  rc=$?
  fail "broker TLS preflight curl exit $rc; no acquisition attempted"
fi
write_state requested "$owner"
code=$(request --request POST --get --data-urlencode "name=$owner" --data-urlencode 'type=assisted_arm64_el9' "$url") ||
  fail 'acquire transport failed; reconcile by requester before retrying'
id=$(jq -er '.name | strings' "$scratch/body" 2>/dev/null) || id=''
if valid_id "$id" && [[ $code == 200 || $code == 201 || $code == 202 ]]; then
  write_state id "$id"  # Record immediately so post cleanup can always release it.
else
  fail "no usable lease ID returned (HTTP $code); reconcile by requester before retrying"
fi

deadline=$((SECONDS + 28 * 60))
while ((SECONDS < deadline)); do
  if code=$(request "$url/$id") && [[ $code == 200 ]]; then
    details=$(jq -cer --arg id "$id" '
      select(.name==$id and .status=="in use") |
      select(.ip|type=="string" and test("^[0-9]+(\\.[0-9]+){3}$")) |
      {name, ip, ssh_port:(.extra |
        if type=="string" then try fromjson catch {} else . end |
        if type=="object" then .ofcir_port_ssh else null end // 22 | tonumber),
        pool:(.pool // "unreported" | strings | select(test("^[a-zA-Z0-9._-]{1,120}$")))} |
      select(.ssh_port % 1 == 0 and .ssh_port >= 1 and .ssh_port <= 65535)
    ' "$scratch/body" 2>/dev/null) || details=''
    if [[ -n $details ]]; then
      write_state lease.json "$details"
      jq -r '"OFCIR Arm: lease ready; pool=\(.pool)"' <<< "$details"
      exit 0
    fi
  fi
  sleep 15
done
fail 'lease never became ready; saved ID is available for post cleanup'
