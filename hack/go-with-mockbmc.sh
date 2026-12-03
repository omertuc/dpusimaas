#!/usr/bin/env bash
# Apply the local Redfish compatibility patch without editing the Go module cache.
set -euo pipefail
cd "$(dirname "$0")/.."
export GOWORK=off
module=github.com/nvidia/doca-platform
go mod download "$module"
upstream=$(go list -m -f '{{.Dir}}' "$module")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R "$upstream" "$tmp/doca-platform"
chmod -R u+w "$tmp/doca-platform"
redfish="$tmp/doca-platform/test/mock/dpuagent/pkg/redfish"
patch --batch --fuzz=0 --no-backup-if-mismatch -d "$redfish" -p1 < hack/mockbmc-host-privilege.patch >&2
cp go.mod go.sum "$tmp/"
go mod edit -modfile "$tmp/go.mod" -replace "$module=$tmp/doca-platform"
command=$1
shift
go "$command" -modfile "$tmp/go.mod" "$@"
