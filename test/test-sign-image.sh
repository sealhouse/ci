#!/usr/bin/env bash
# test-sign-image.sh: sign-image.sh and verify-image.sh, with a cosign that records its calls.
set -euo pipefail
unset GITHUB_REPOSITORY_OWNER SEALHOUSE_ORG

ci_root="$(cd "$(dirname "$0")/.." && pwd)"
t="$(mktemp -d)"
trap 'rm -rf "${t}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# A cosign that records its arguments, and fails verify when asked to.
mkdir -p "${t}/bin"
cat >"${t}/bin/cosign" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"${COSIGN_LOG}"
[ "$1" != verify ] || [ -z "${COSIGN_VERIFY_FAILS:-}" ]
SH
chmod +x "${t}/bin/cosign"
export PATH="${t}/bin:${PATH}" COSIGN_LOG="${t}/log"
unset ACTIONS_ID_TOKEN_REQUEST_URL COSIGN_VERIFY_FAILS
export GITHUB_REPOSITORY=securesign-pqc/fulcio GITHUB_SHA=1111111111111111111111111111111111111111
sign() { "${ci_root}/hack/sign-image.sh" "$@" 2>"${t}/err"; }
d=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

: >"${COSIGN_LOG}"
sign "localhost:5001/securesign-pqc/fulcio@${d}" || fail "a local image: $(cat "${t}/err")"
[ ! -s "${COSIGN_LOG}" ] || fail "a local image was signed: $(cat "${COSIGN_LOG}")"
ok "an image in a localhost registry is left unsigned"

! sign "ghcr.io/securesign-pqc/fulcio@${d}" || fail "signed without an OIDC token"
grep -q "id-token: write" "${t}/err" || fail "no-token error: $(cat "${t}/err")"
[ ! -s "${COSIGN_LOG}" ] || fail "cosign ran without a token"
ok "a ghcr image without an OIDC token fails, naming the permission"

export ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example
! sign "ghcr.io/securesign-pqc/fulcio:tag" || fail "signed a tag"
grep -q "not pinned by digest" "${t}/err" || fail "tag error: $(cat "${t}/err")"
ok "a reference by tag fails"

sign "ghcr.io/securesign-pqc/fulcio@${d}" "localhost:5001/securesign-pqc/x@${d}" "ghcr.io/securesign-pqc/pqc-catalog@${d}" || fail "signing: $(cat "${t}/err")"
verify() { echo "verify --certificate-identity-regexp ^https://github\\.com/securesign-pqc/ci/\\.github/workflows/merge\\.yaml@ --certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-github-workflow-repository $2 --certificate-github-workflow-sha $3 $1"; }
expected="sign --yes ghcr.io/securesign-pqc/fulcio@${d}
$(verify "ghcr.io/securesign-pqc/fulcio@${d}" securesign-pqc/fulcio "${GITHUB_SHA}")
sign --yes ghcr.io/securesign-pqc/pqc-catalog@${d}
$(verify "ghcr.io/securesign-pqc/pqc-catalog@${d}" securesign-pqc/fulcio "${GITHUB_SHA}")"
[ "$(cat "${COSIGN_LOG}")" = "${expected}" ] || fail "cosign calls: $(cat "${COSIGN_LOG}")"
ok "each ghcr image is signed by digest, then verified as ci's merge workflow for this repository and commit"

: >"${COSIGN_LOG}"
! COSIGN_VERIFY_FAILS=1 sign "ghcr.io/securesign-pqc/fulcio@${d}" || fail "a signature that does not verify passed"
ok "a signature that does not verify fails"

# verify-image.sh, as the bump lane runs it: no OIDC token needed.
unset ACTIONS_ID_TOKEN_REQUEST_URL
c=2222222222222222222222222222222222222222
: >"${COSIGN_LOG}"
"${ci_root}/hack/verify-image.sh" "ghcr.io/securesign-pqc/tsa@${d}" securesign-pqc/timestamp-authority "${c}" || fail "verify"
[ "$(cat "${COSIGN_LOG}")" = "$(verify "ghcr.io/securesign-pqc/tsa@${d}" securesign-pqc/timestamp-authority "${c}")" ] ||
  fail "verify calls: $(cat "${COSIGN_LOG}")"
ok "verify checks the merge workflow identity, the fork and the commit"
! COSIGN_VERIFY_FAILS=1 "${ci_root}/hack/verify-image.sh" "ghcr.io/securesign-pqc/tsa@${d}" securesign-pqc/timestamp-authority "${c}" 2>"${t}/err" ||
  fail "an unsigned image verified"
grep -q "no signature from ci's merge workflow for securesign-pqc/timestamp-authority at ${c}" "${t}/err" || fail "unsigned error: $(cat "${t}/err")"
ok "an image without that signature fails, naming the fork and commit"
: >"${COSIGN_LOG}"
"${ci_root}/hack/verify-image.sh" "localhost:5001/securesign-pqc/tsa@${d}" securesign-pqc/timestamp-authority "${c}" || fail "local verify"
[ ! -s "${COSIGN_LOG}" ] || fail "a local image was verified"
ok "a local image is not verified"

: >"${COSIGN_LOG}"
GITHUB_REPOSITORY_OWNER=elsewhere SEALHOUSE_ORG=elsewhere \
  "${ci_root}/hack/verify-image.sh" "ghcr.io/elsewhere/tsa@${d}" elsewhere/timestamp-authority "${c}" || fail "verify elsewhere"
[ "$(cat "${COSIGN_LOG}")" = "$(verify "ghcr.io/elsewhere/tsa@${d}" elsewhere/timestamp-authority "${c}")" ] ||
  fail "the running org moved the trusted identity: $(cat "${COSIGN_LOG}")"
ok "the trusted signer is ci_org's merge workflow, whichever org runs the check"

org() { (unset GITHUB_REPOSITORY_OWNER SEALHOUSE_ORG; for v in "$@"; do export "${v?}"; done; source "${ci_root}/hack/org.sh"; echo "${ci_org} ${gh_org}"); }
[ "$(org)" = "securesign-pqc securesign-pqc" ] || fail "default: $(org)"
[ "$(org GITHUB_REPOSITORY_OWNER=runner)" = "securesign-pqc runner" ] || fail "owner: $(org GITHUB_REPOSITORY_OWNER=runner)"
[ "$(org GITHUB_REPOSITORY_OWNER=runner SEALHOUSE_ORG=set)" = "securesign-pqc set" ] || fail "override: $(org GITHUB_REPOSITORY_OWNER=runner SEALHOUSE_ORG=set)"
ok "gh_org is SEALHOUSE_ORG, else the workflow's owner, else ci_org; ci_org stays fixed"
