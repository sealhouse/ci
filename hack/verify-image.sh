#!/usr/bin/env bash
# verify-image.sh REF@DIGEST REPO COMMIT checks that REF carries a keyless signature from ci's merge workflow, run for
# the GitHub repository REPO (owner/name) at COMMIT. Images in a localhost registry, from local lanes, are unsigned.
set -euo pipefail

[ $# -eq 3 ] || { echo "usage: $0 REF@DIGEST REPO COMMIT" >&2; exit 2; }
ref="$1" repo="$2" commit="$3"
# shellcheck source=hack/org.sh
source "$(dirname "$0")/org.sh"
case "${ref}" in localhost:*) exit 0 ;; esac
case "${ref}" in *@sha256:*) ;; *) echo "verify-image.sh: ${ref} is not pinned by digest" >&2; exit 1 ;; esac
# A reusable workflow's certificate names the workflow that ran; the calling repository and commit are claims of their own.
cosign verify \
  --certificate-identity-regexp "^https://github\\.com/${ci_org}/ci/\\.github/workflows/merge\\.yaml@" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-github-workflow-repository "${repo}" \
  --certificate-github-workflow-sha "${commit}" \
  "${ref}" >/dev/null || { echo "verify-image.sh: ${ref} has no signature from ci's merge workflow for ${repo} at ${commit}" >&2; exit 1; }
