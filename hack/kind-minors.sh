#!/usr/bin/env bash
# kind-minors.sh prints the Kubernetes minors images.lock pins kind nodes for, newest first, as a JSON list of
# {minor, version}: version is cluster-up.sh's KIND_VERSION, empty for the newest, KIND_NODE.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=hack/lib.sh
source "${root}/hack/lib.sh"

newest="$(lock KIND_NODE | sed -nE 's#^[^:]+:v([0-9]+\.[0-9]+)\..*#\1#p')"
[ -n "${newest}" ] || { echo "KIND_NODE names no vX.Y tag" >&2; exit 1; }
sed -nE 's/^KIND_NODE_([0-9]+)_([0-9]+)=.*/\1.\2/p' "${root}/images.lock" | sort -rV |
  jq -cnR --arg n "${newest}" '[{minor: $n, version: ""}] + [inputs | {minor: ., version: .}]'
