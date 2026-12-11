#!/usr/bin/env bash
# pin-ci.sh SHA FILE... pins caller workflows to ci commit SHA.
set -euo pipefail

sha="$1"
shift
# shellcheck source=hack/org.sh
source "$(dirname "$0")/org.sh"
[[ "${sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "bad commit ${sha}" >&2; exit 1; }
# A caller naming another org's ci, as before a rename, moves to ci_org's.
sed -i -E "s#[A-Za-z0-9-]+/ci/(\.github/workflows/[a-z-]+\.yaml@)[0-9a-f]{40}#${ci_org}/ci/\1${sha}#; s#^( *ci-ref: )[0-9a-f]{40}#\1${sha}#" "$@"
