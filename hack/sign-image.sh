#!/usr/bin/env bash
# sign-image.sh REF@DIGEST... signs each image keylessly, as the merge lane's GitHub workflow identity, in the public
# Sigstore, then checks the signature verifies. Images in a localhost registry, from local and PR lanes, are left unsigned.
set -euo pipefail

[ $# -gt 0 ] || { echo "usage: $0 REF@DIGEST..." >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"

for ref in "$@"; do
  case "${ref}" in localhost:*) continue ;; esac
  case "${ref}" in *@sha256:*) ;; *) echo "sign-image.sh: ${ref} is not pinned by digest" >&2; exit 1 ;; esac
  [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] ||
    { echo "sign-image.sh: no OIDC token to sign ${ref}; the calling workflow must grant id-token: write" >&2; exit 1; }
  cosign sign --yes "${ref}" >&2
  "${root}/hack/verify-image.sh" "${ref}" "${GITHUB_REPOSITORY:?}" "${GITHUB_SHA:?}"
  echo "signed ${ref}" >&2
done
