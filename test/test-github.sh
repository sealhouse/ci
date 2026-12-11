#!/usr/bin/env bash
# Runs ci's GitHub scripts against real git repos, a real registry and a fake API.
set -euo pipefail
unset GITHUB_REPOSITORY_OWNER SEALHOUSE_ORG
# Quick retries: the fake fails some paths on purpose.
export SEALHOUSE_API_RETRY="--retry 2 --retry-delay 1"

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "${root}/hack/lib.sh"
hack="${root}/hack"
t="$(mktemp -d)"
api_port=5005 reg_port=5004 reg=test-github-registry
cleanup() {
  [ -z "${api_pid:-}" ] || kill "${api_pid}" 2>/dev/null || true
  docker rm -f "${reg}" >/dev/null 2>&1 || true
  chmod -R u+w "${t}" 2>/dev/null || true
  rm -rf "${t}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

log="${t}/api.log"
touch "${log}"
python3 "${root}/test/fake-github.py" "${api_port}" "${log}" &
api_pid=$!
export GITHUB_API_URL="http://127.0.0.1:${api_port}"
until curl -fs -X POST -d '{}' "${GITHUB_API_URL}/__state" >/dev/null; do sleep 0.1; done
state() { curl -fs -X POST -d "$1" "${GITHUB_API_URL}/__state" >/dev/null; }
calls() { jq -c --arg m "$1" --arg p "$2" 'select(.method == $m and (.path | test($p)))' "${log}"; }
reset_log() { : >"${log}"; }
expect_fail() { if "$@" >"${t}/out" 2>&1; then fail "expected a refusal: $*"; fi; }

docker rm -f "${reg}" >/dev/null 2>&1 || true
docker run -d --rm -p "127.0.0.1:${reg_port}:5000" --name "${reg}" "$(lock REGISTRY)" >/dev/null
registry="localhost:${reg_port}"
export REGISTRY_HOST="${registry}"
until crane catalog --insecure "${registry}" >/dev/null 2>&1; do sleep 0.2; done
openssl genrsa -out "${t}/key.pem" 2048 2>/dev/null
openssl rsa -in "${t}/key.pem" -pubout -out "${t}/pub.pem" 2>/dev/null
key="$(cat "${t}/key.pem")"
export BOT_APP_ID=11 BOT_APP_KEY="${key}" DISPATCH_APP_ID=22 DISPATCH_APP_KEY="${key}" SYNC_APP_ID=33 SYNC_APP_KEY="${key}"

# request-lane: a token limited to actions on ci, from a JWT the key signed.
"${hack}/request-lane.sh" sealhouse-bump.yaml fork=cosign image=x >/dev/null
jwt="$(calls GET /installation | jq -r .auth | sed 's/^Bearer //')"
printf '%s.%s' "${jwt%%.*}" "$(cut -d. -f2 <<<"${jwt}")" >"${t}/signed"
cut -d. -f3 <<<"${jwt}" | tr -- '-_' '+/' | awk '{ l = length($0) % 4; printf "%s%s", $0, substr("==", 1, l ? 4 - l : 0) }' |
  openssl base64 -d -A >"${t}/sig"
openssl dgst -sha256 -verify "${t}/pub.pem" -signature "${t}/sig" "${t}/signed" >/dev/null || fail "the JWT does not verify"
cut -d. -f2 <<<"${jwt}" | tr -- '-_' '+/' | awk '{ l = length($0) % 4; printf "%s%s", $0, substr("==", 1, l ? 4 - l : 0) }' |
  openssl base64 -d -A | jq -e '.iss == "22"' >/dev/null || fail "the JWT names the wrong App"
calls POST access_tokens | jq -e '.body == {permissions: {actions: "write"}, repositories: ["ci"]}' >/dev/null || fail "dispatch token scope"
calls POST 'securesign-pqc/ci/actions/workflows/sealhouse-bump.yaml/dispatches' |
  jq -e '.auth == "Bearer installation-token" and .body == {ref: "main", inputs: {fork: "cosign", image: "x"}}' >/dev/null || fail "dispatch"
ok "request-lane signs a JWT, narrows its token and dispatches"

# bump-pr. The registry holds the fork's image under its merge lane's tag, and the fork's commit is
# scanned against a local vulnerability database in which example.com/vulnlib's Bad is fixed in v1.0.1.
export GOVULNDB="file://${t}/vulndb"
mkdir -p "${t}/vulndb/index" "${t}/vulndb/ID"
echo '{"modified": "2026-01-01T00:00:00Z"}' >"${t}/vulndb/index/db.json"
echo '[{"path": "example.com/vulnlib", "vulns": [{"id": "GO-2099-0001", "modified": "2026-01-01T00:00:00Z", "fixed": "1.0.1"}]}]' >"${t}/vulndb/index/modules.json"
jq -n '{schema_version: "1.3.1", id: "GO-2099-0001", modified: "2026-01-01T00:00:00Z", published: "2026-01-01T00:00:00Z", summary: "Bad is bad",
  affected: [{package: {name: "example.com/vulnlib", ecosystem: "Go"}, ranges: [{type: "SEMVER", events: [{introduced: "0"}, {fixed: "1.0.1"}]}],
    ecosystem_specific: {imports: [{path: "example.com/vulnlib", symbols: ["Bad"]}]}}]}' >"${t}/vulndb/ID/GO-2099-0001.json"
gover="$(go env GOVERSION | sed -E 's/^go([0-9]+\.[0-9]+).*/\1/')"
tsa="${t}/tsa-src"
git init -q -b rhtas/main "${tsa}"
printf 'module example.com/tsa\n\ngo %s\n' "${gover}" >"${tsa}/go.mod"
printf 'package tsa\n' >"${tsa}/tsa.go"
git -C "${tsa}" add -A
git -C "${tsa}" -c user.name=test -c user.email=test@test.invalid commit -q -m tsa
mkdir -p "${t}/origin"
git clone -q --bare "${tsa}" "${t}/origin/timestamp-authority.git"
export SEALHOUSE_GIT_BASE="${t}/origin"
: >"${t}/empty"
tar -C "${t}" -cf "${t}/layer.tar" empty
commit="$(git -C "${tsa}" rev-parse HEAD)"
crane append --insecure -f "${t}/layer.tar" -t "${registry}/securesign-pqc/tsa:rhtas-main-${commit:0:12}" >/dev/null 2>&1
digest="$(crane digest --insecure "${registry}/securesign-pqc/tsa:rhtas-main-${commit:0:12}")"
image="${registry}/securesign-pqc/tsa@${digest}"
file=versions/2.0/images.env
state "$(jq -n --arg f "${file}" '{files: {($f): "# Pins.\nTSA_IMAGE=old\nOTHER_IMAGE=keep\n"},
  pulls: [{number: 9, node_id: "PR_old", head: {ref: "bump/2.0-tsa-image-aaaaaaaaaaaa", sha: "d"}},
          {number: 8, node_id: "PR_keep", head: {ref: "bump/2.0-fulcio-image-aaaaaaaaaaaa", sha: "e"}}]}')"
reset_log
"${hack}/bump-pr.sh" timestamp-authority "${commit}" "${image}" rhtas/main >/dev/null
calls POST access_tokens | jq -e '.body == {permissions: {contents: "write", pull_requests: "write", members: "read"}, repositories: ["secure-sign-pqc-operator"]}' >/dev/null || fail "bot token scope"
calls POST /git/blobs | jq -r .body.content | grep -qx "TSA_IMAGE=${image}" || fail "the blob does not pin the image"
calls POST /git/blobs | jq -r .body.content | grep -qx 'OTHER_IMAGE=keep' || fail "the blob lost a pin"
calls POST /git/commits | jq -e --arg s "Bump the 2.0 tsa image to timestamp-authority rhtas/main ${commit:0:12}" \
  '.body.message == $s and (.body | has("author") | not) and (.body | has("committer") | not)' >/dev/null || fail "the commit must be unattributed so GitHub signs it"
calls POST /git/refs | jq -e --arg r "refs/heads/bump/2.0-tsa-image-${commit:0:12}" '.body.ref == $r' >/dev/null || fail "bump branch"
calls POST 'operator/pulls$' | jq -e '.body.base == "main"' >/dev/null || fail "bump PR"
calls PATCH 'pulls/9$' | jq -e '.body.state == "closed"' >/dev/null || fail "stale PR left open"
calls DELETE 'bump/2.0-tsa-image-aaaaaaaaaaaa$' | grep -q . || fail "stale branch left"
[ -z "$(calls PATCH 'pulls/8$')" ] || fail "closed another image's PR"
calls POST /graphql | jq -e '.body.variables.id == "PR_new" and (.body.query | test("mergeMethod: SQUASH"))' >/dev/null || fail "auto-merge"
calls POST 'operator/pulls/[0-9]+/requested_reviewers$' | jq -e '.body == {team_reviewers: ["maintainers"]}' >/dev/null || fail "bump-pr review request"
ok "bump-pr opens one PR, asks the maintainers for a review, closes the stale one and asks for auto-merge"

state "$(jq -n --arg f "${file}" '{files: {($f): "TSA_IMAGE=old\n"}, pulls: [], reviews_refused: true}')"
reset_log
"${hack}/bump-pr.sh" timestamp-authority "${commit}" "${image}" rhtas/main >"${t}/out" 2>&1 || fail "a refused review request stopped bump-pr"
grep -q '::warning::could not request a review from securesign-pqc/maintainers' "${t}/out" || fail "no warning for a refused review request"
calls POST /graphql | grep -q . || fail "a refused review request skipped auto-merge"
state '{"reviews_refused": false}'
ok "bump-pr warns and carries on when GitHub refuses the review request"

state "$(jq -n --arg f "${file}" '{files: {($f): "TSA_IMAGE=old\n"}, pulls: [], graphql_error: true}')"
expect_fail "${hack}/bump-pr.sh" timestamp-authority "${commit}" "${image}" rhtas/main
state '{"graphql_error": false}'
ok "bump-pr fails when GitHub refuses auto-merge"

bump() { printf '{"number": %s, "node_id": "x", "head": {"ref": "%s", "sha": "%s"}}' "$1" "$2" "$3"; }
green='[{"name": "pr / pr", "status": "completed", "conclusion": "success"}]'
running='[{"name": "pr / pr", "status": "in_progress", "conclusion": null}]'
red='[{"name": "pr / pr", "status": "completed", "conclusion": "failure"}]'
bumps="[$(bump 2 ci-pin/bbb sha2), $(bump 1 ci-pin/aaa sha1), $(bump 3 feature sha3)]"
behind='{"ci-pin/aaa": 2, "ci-pin/bbb": 1, "feature": 9}'
update_with() { # CHECKS_BY_SHA BEHIND [EXTRA_STATE]
  state "$(jq -nc --argjson p "${bumps}" --argjson c "$1" --argjson b "$2" --argjson x "${3:-{\}}" \
    '{pulls: $p, checks: [], checks_by_sha: $c, behind: $b, jobs: {}, compare_commits: {}} + $x')"
  reset_log
  "${hack}/bump-update.sh" >"${t}/out"
}
update_with "{\"sha1\": ${green}, \"sha2\": ${green}, \"sha3\": ${green}}" "${behind}"
calls POST access_tokens | jq -e '.body.permissions.checks == "read" and .body.permissions.actions == "read"' >/dev/null || fail "bump-update cannot read checks and their steps"
calls PUT 'pulls/1/update-branch$' | jq -e '.body.expected_head_sha == "sha1"' >/dev/null || fail "oldest bump PR not updated"
[ "$(calls PUT update-branch | wc -l)" -eq 1 ] || fail "updated more than one PR"
ok "bump-update updates only the oldest PR behind main"

update_with "{\"sha1\": ${running}, \"sha2\": ${green}}" '{"ci-pin/bbb": 1}'
[ -z "$(calls PUT update-branch)" ] || fail "updated a PR while another runs its checks"
grep -q 'PR 1 .*waiting' "${t}/out" || fail "running checks must wait"
update_with "{\"sha2\": ${green}}" "${behind}"
[ -z "$(calls PUT update-branch)" ] || fail "updated a PR before another's checks started"
handoff_green='[{"name": "pr / pr", "status": "completed", "conclusion": "success"}, {"name": "pr / hand-off", "status": "in_progress", "conclusion": null}]'
update_with "{\"sha1\": ${handoff_green}, \"sha2\": ${green}}" "${behind}"
calls PUT 'pulls/1/update-branch$' | grep -q . || fail "a running hand-off held bump-update"
ok "bump-update waits for a PR whose checks are not finished, but not for the hand-off"

update_with "{\"sha1\": ${red}, \"sha2\": ${green}}" "${behind}"
calls PUT 'pulls/2/update-branch$' | jq -e '.body.expected_head_sha == "sha2"' >/dev/null || fail "a failed PR blocked the next"
[ "$(calls PUT update-branch | wc -l)" -eq 1 ] || fail "updated a failed PR"
grep -q 'PR 1 .*needs a maintainer: pr / pr' "${t}/out" || fail "failed PR not reported"
ok "bump-update skips a failed PR"

# A PR that failed only at the Replaces step, before main merged the replaces PR, is tried on main once.
red_rep='[{"id": 501, "name": "pr / pr", "status": "completed", "conclusion": "failure"}]'
rep_steps='[{"name": "Unit tests", "conclusion": "success"}, {"name": "Replaces", "conclusion": "failure"}]'
test_steps='[{"name": "Unit tests", "conclusion": "failure"}, {"name": "Replaces", "conclusion": "skipped"}]'
rep_commit() { jq -nc --arg a "${2:-sealhouse-bot[bot]}" --arg m "$1" '[{author: {login: "someone"}, commit: {message: "Pin ci"}}, {author: {login: $a}, commit: {message: $m}}]'; }
op_rep="$(rep_commit "Replace modules as ci's replaces.lock 139ac6547df7 asks")"
retry_with() { # STEPS COMMITS
  update_with "{\"sha1\": ${red_rep}, \"sha2\": ${green}}" "${behind}" \
    "$(jq -nc --argjson s "$1" --argjson c "$2" '{jobs: {"501": {steps: $s}}, compare_commits: {"sha1...main": $c}}')"
}
retry_with "${rep_steps}" "${op_rep}"
calls GET 'actions/jobs/501$' | grep -q . || fail "the failed job's steps were not read"
calls PUT 'pulls/1/update-branch$' | jq -e '.body.expected_head_sha == "sha1"' >/dev/null || fail "a PR that failed for a replace main has since taken was not tried on main: $(cat "${t}/out")"
[ "$(calls PUT update-branch | wc -l)" -eq 1 ] || fail "updated more than one PR"
grep -q 'PR 1 .*failed only for a replace main has since taken: trying it on main' "${t}/out" || fail "the retry not reported"
retry_with "${test_steps}" "${op_rep}"
[ -z "$(calls PUT 'pulls/1/update-branch$')" ] || fail "tried a PR again that failed its tests"
calls PUT 'pulls/2/update-branch$' | grep -q . || fail "a PR that failed its tests blocked the next"
retry_with "${rep_steps}" '[]'
[ -z "$(calls PUT 'pulls/1/update-branch$')" ] || fail "tried a PR again before main had a replaces PR"
retry_with "${rep_steps}" "$(rep_commit "Replace modules as ci's replaces.lock 139ac6547df7 asks" someone)"
[ -z "$(calls PUT 'pulls/1/update-branch$')" ] || fail "took a replaces subject someone else wrote"
grep -q 'PR 1 .*needs a maintainer: pr / pr' "${t}/out" || fail "a PR main has no replace for not reported"
grep -qx '      - name: Replaces' "${hack}/../.github/workflows/pr.yaml" || fail "the PR lane's Replaces step, which replace_retry names, has gone"
# The lane as it is now: the checks and the e2e tests in jobs of their own, and the pr job failing for either.
red_split='[{"id": 501, "name": "pr / checks", "status": "completed", "conclusion": "failure"},
  {"id": 502, "name": "pr / pr", "status": "completed", "conclusion": "failure"},
  {"id": 503, "name": "pr / e2e", "status": "completed", "conclusion": "skipped"}]'
gate_steps='[{"name": "Checks and e2e", "conclusion": "failure"}]'
split_with() { # CHECKS_STEPS [E2E_CONCLUSION E2E_STEPS]
  local r
  r="$(jq -c --arg e "${2:-skipped}" 'map(if .id == 503 then .conclusion = $e else . end)' <<<"${red_split}")"
  update_with "{\"sha1\": ${r}, \"sha2\": ${green}}" "${behind}" \
    "$(jq -nc --argjson s "$1" --argjson g "${gate_steps}" --argjson e "${3:-[]}" --argjson c "${op_rep}" \
      '{jobs: {"501": {steps: $s}, "502": {steps: $g}, "503": {steps: $e}}, compare_commits: {"sha1...main": $c}}')"
}
split_with "${rep_steps}"
calls PUT 'pulls/1/update-branch$' | jq -e '.body.expected_head_sha == "sha1"' >/dev/null ||
  fail "a PR whose checks failed only at Replaces was not tried on main for its pr job's failure: $(cat "${t}/out")"
split_with "${rep_steps}" success '[{"name": "E2E", "conclusion": "success"}]'
calls PUT 'pulls/1/update-branch$' | grep -q . || fail "a PR with green e2e tests that failed only at Replaces was not tried on main"
split_with "${rep_steps}" failure '[{"name": "E2E", "conclusion": "failure"}]'
[ -z "$(calls PUT 'pulls/1/update-branch$')" ] || fail "tried a PR again that failed its e2e tests"
split_with "${test_steps}"
[ -z "$(calls PUT 'pulls/1/update-branch$')" ] || fail "tried a PR again that failed its unit tests"
grep -qx '      - name: Checks and e2e' "${hack}/../.github/workflows/pr.yaml" || fail "the PR lane's Checks and e2e step, which replace_retry names, has gone"
ok "bump-update tries a PR that failed only at Replaces again once main has merged a replaces PR, and no other failed PR"

sed -n '/^  hand-off:/,/^    runs-on:/p' "${hack}/../.github/workflows/pr.yaml" | grep -qF "!cancelled() && needs.pr.result == 'success' &&" ||
  fail "the hand-off is skipped whenever a caller runs no e2e, without its own status check on pr"
ok "the PR lane hands off a green PR whether or not its caller runs e2e"

merge_yaml="${hack}/../.github/workflows/merge.yaml"
asking="$(awk '/^  [a-z-]+:$/ { job = $1 } /request-lane\.sh/ { print job }' "${merge_yaml}" | sort -u | tr '\n' ' ')"
[ "${asking}" = "hand-off: promote-hand-off: " ] || fail "jobs that ask for the next lane: ${asking}"
sed -n '/^  hand-off:/,/^    runs-on:/p' "${merge_yaml}" | grep -qx '    needs: merge' || fail "hand-off does not follow merge"
sed -n '/^  promote-hand-off:/,/^    runs-on:/p' "${merge_yaml}" | grep -qx '    needs: \[publish, promote\]' || fail "promote-hand-off does not follow promote"
ok "the merge lane asks for the next lane only from hand-off jobs, so a failed one re-runs alone"

update_with "{\"sha1\": ${green}, \"sha2\": ${green}}" '{"ci-pin/bbb": 1}'
calls PUT 'pulls/2/update-branch$' | grep -q . || fail "a current green PR blocked the next"
update_with "{\"sha1\": ${green}, \"sha2\": ${green}}" '{}'
[ -z "$(calls PUT update-branch)" ] || fail "updated a current PR"
ok "bump-update passes over current green PRs and leaves them alone"

state "{\"pulls\": [$(bump 4 ci-pin/abc sha4)], \"checks\": [], \"checks_by_sha\": {\"sha4\": ${green}}, \"behind\": {\"ci-pin/abc\": 1}}"
reset_log
"${hack}/bump-update.sh" >/dev/null
calls PUT 'pulls/4/update-branch$' | grep -q . || fail "ci-pin PR not updated"
calls POST access_tokens | jq -e '.body.permissions.workflows == "write"' >/dev/null || fail "main can carry workflow changes"
ok "bump-update also takes ci-pin PRs"

update_with "{\"sha1\": ${green}, \"sha2\": ${green}}" "${behind}" || true
state '{"fail_paths": ["pulls/1/update-branch$"]}'
reset_log
"${hack}/bump-update.sh" >"${t}/out" || fail "a refused update stopped bump-update"
state '{"fail_paths": []}'
grep -q 'PR 1 .*could not be updated' "${t}/out" || fail "a refused update not reported"
calls PUT 'pulls/2/update-branch$' | grep -q . || fail "a refused update blocked the next PR"
ok "bump-update reports a PR GitHub will not update, and goes on to the next"

# Bumps of two images, on neighbouring lines, and a bump left behind by a newer one of the same image.
h12="aaaaaaaaaaaa" i12="bbbbbbbbbbbb" d64="$(printf 'c%.0s' {1..64})" e64="$(printf 'e%.0s' {1..64})"
main_env=$'# Pins.\nTSA_IMAGE=ghcr.io/securesign-pqc/tsa@sha256:new\nFULCIO_IMAGE=ghcr.io/securesign-pqc/fulcio@sha256:old\n'
tsa_pr="$(jq -nc --arg r "bump/2.0-tsa-image-${h12}" '{number: 11, node_id: "x", title: "Bump the 2.0 tsa image to timestamp-authority rhtas/main aaaaaaaaaaaa", head: {ref: $r, sha: "shaT"}}')"
ful_pr="$(jq -nc --arg r "bump/2.0-fulcio-image-${i12}" '{number: 12, node_id: "x", title: "Bump the 2.0 fulcio image to fulcio rhtas/main bbbbbbbbbbbb", head: {ref: $r, sha: "shaF"}}')"
rebuild_with() { # PULLS FILES_AT BEHIND
  state "$(jq -nc --argjson p "$1" --argjson f "$2" --argjson b "$3" --argjson g "${green}" --arg m "${main_env}" \
    '{pulls: $p, files_at: ({main: {"versions/2.0/images.env": $m}} + $f), checks: [], checks_by_sha: {shaT: $g, shaF: $g}, behind: $b}')"
  reset_log
  "${hack}/bump-update.sh" >"${t}/out" || fail "bump-update failed: $(cat "${t}/out")"
}
rebuild_with "[${ful_pr}]" "$(jq -nc --arg e "# Pins.
TSA_IMAGE=ghcr.io/securesign-pqc/tsa@sha256:old
FULCIO_IMAGE=ghcr.io/securesign-pqc/fulcio@sha256:${d64}
" '{shaF: {"versions/2.0/images.env": $e}}')" "{\"bump/2.0-fulcio-image-${i12}\": 1}"
[ -z "$(calls PUT update-branch)" ] || fail "a bump was merged with main, not rebuilt"
calls POST /git/blobs | jq -j .body.content | diff - <(printf '# Pins.\nTSA_IMAGE=ghcr.io/securesign-pqc/tsa@sha256:new\nFULCIO_IMAGE=ghcr.io/securesign-pqc/fulcio@sha256:%s\n' "${d64}") >/dev/null ||
  fail "the rebuilt bump is not main with its image line: $(calls POST /git/blobs | jq -r .body.content)"
calls POST /git/commits | jq -e '.body.parents == ["'"$(printf 'a%.0s' {1..40})"'"] and (.body.message | startswith("Bump the 2.0 fulcio image"))' >/dev/null || fail "the rebuilt bump is not on main"
calls PATCH "git/refs/heads/bump/2.0-fulcio-image-${i12}$" | jq -e '.body.force == true and (.body.sha | length) == 40' >/dev/null || fail "the bump branch was not moved"
ok "bump-update rebuilds a bump on main, keeping main's other image, instead of merging the neighbouring line"

rebuild_with "[${tsa_pr}, ${ful_pr}]" "$(jq -nc --arg e "TSA_IMAGE=ghcr.io/securesign-pqc/tsa@sha256:new
" '{shaT: {"versions/2.0/images.env": $e}}')" "{\"bump/2.0-tsa-image-${h12}\": 1, \"bump/2.0-fulcio-image-${i12}\": 1}"
calls PATCH 'pulls/11$' | jq -e '.body.state == "closed"' >/dev/null || fail "a bump main already has was left open"
calls DELETE "git/refs/heads/bump/2.0-tsa-image-${h12}$" | grep -q . || fail "a bump main already has kept its branch"
[ -z "$(calls POST /git/commits)" ] || fail "rebuilt a bump main already has"
ok "bump-update closes a bump whose image main already pins"

rebuild_with "[${tsa_pr}, ${ful_pr}]" "$(jq -nc --arg e "FULCIO_IMAGE=ghcr.io/securesign-pqc/fulcio@sha256:${d64}
" '{shaF: {"versions/2.0/images.env": $e}}')" "{\"bump/2.0-tsa-image-${h12}\": 1, \"bump/2.0-fulcio-image-${i12}\": 1}"
grep -q 'PR 11 .*could not be rebuilt on main' "${t}/out" || fail "a bump that cannot be rebuilt not reported"
calls PATCH "git/refs/heads/bump/2.0-fulcio-image-${i12}$" | grep -q . || fail "a bump that cannot be rebuilt blocked the next"
ok "bump-update reports a bump it cannot rebuild, and goes on to the next"
state '{"files_at": {}}'

# bot-merge.
p40="$(printf 'd%.0s' {1..40})" o40="$(printf 'e%.0s' {1..40})" x40="$(printf 'f%.0s' {1..40})"
botpr() { printf '{"number": %s, "node_id": "x", "user": {"login": "%s"}, "head": {"ref": "%s", "sha": "%s"}}' "$1" "$3" "$2" "sha$1"; }
signed() { jq -nc --arg m "$1" --arg a "${2:-sealhouse-bot[bot]}" --argjson v "${3:-true}" '[{author: {login: $a}, committer: {login: "web-flow"}, commit: {message: $m, verification: {verified: $v}}}]'; }
pinfile() { # FILE OLD NEW [EXTRA_LINE]
  jq -nc --arg f "$1" --arg o "$2" --arg n "$3" --arg x "${4:-}" '{filename: $f, status: "modified",
    patch: ("@@ -1,4 +1,4 @@\n jobs:\n-    uses: securesign-pqc/ci/.github/workflows/pr.yaml@\($o)\n+    uses: securesign-pqc/ci/.github/workflows/pr.yaml@\($n)\n     with:\n-      ci-ref: \($o)\n+      ci-ref: \($n)" + (if $x == "" then "" else "\n+" + $x end))}'
}
pin_msg="UPSTREAM: <drop>: Pin ci ${p40:0:12}

Ci-Pin: ${p40}"
merge_with() { # PULLS EXTRA_STATE
  state "$(jq -nc --argjson p "$1" --argjson g "${green}" --argjson x "${2:-{\}}" '{pulls: $p, checks: $g, checks_by_sha: {}, compare_status: {}, behind: {}, merge_refused: [], update_refused: [], pr_commits: {}, pr_files: {}, jobs: {}, compare_commits: {}} + $x')"
  reset_log
  "${hack}/bot-merge.sh" app rhtas/main >"${t}/out"
}
good_pin="$(pinfile .github/workflows/sealhouse-pr.yaml "${o40}" "${p40}")"
good_rep='[{"filename": "go.mod", "status": "modified"}, {"filename": "tools/go.sum", "status": "modified"}]'
merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]'), $(botpr 6 replaces/abc 'sealhouse-bot[bot]'), $(botpr 7 bump/2.0-tsa-image-abc 'sealhouse-bot[bot]'), $(botpr 8 ci-pin/xyz someone), $(botpr 10 vulns/abc 'sealhouse-bot[bot]')]" \
  "$(jq -nc --argjson pc "$(signed "${pin_msg}")" --argjson rc "$(signed $'UPSTREAM: <drop>: Replace modules\n\nGo-Replaces: replaces.lock')" \
    --argjson vc "$(signed $'UPSTREAM: <drop>: Fix GO-2099-0001\n\nGo-Get: . example.com/vulnlib@v1.0.1')" \
    --argjson pf "[${good_pin}]" --argjson rf "${good_rep}" '{pr_commits: {"4": $pc, "6": $rc, "10": $vc}, pr_files: {"4": $pf, "6": $rf, "10": $rf}}')"
calls POST access_tokens | jq -e '.body == {permissions: {contents: "write", pull_requests: "write", checks: "read", actions: "read", workflows: "write"}, repositories: ["app", "ci"]}' >/dev/null || fail "bot-merge token scope"
calls PUT 'pulls/4/merge$' | jq -e --arg p "${p40}" '.body == {merge_method: "squash", sha: "sha4", commit_title: "UPSTREAM: <drop>: Pin ci \($p[0:12])", commit_message: "Ci-Pin: \($p)"}' >/dev/null || fail "ci-pin merge keeps its trailer"
calls GET "ci/compare/${p40}...main" | grep -q . || fail "the pin was not checked against ci main"
calls PUT 'pulls/6/merge$' | jq -e '.body.commit_message == "Go-Replaces: replaces.lock"' >/dev/null || fail "replaces merge keeps its trailer"
calls PUT 'pulls/10/merge$' | jq -e '.body == {merge_method: "squash", sha: "sha10", commit_title: "UPSTREAM: <drop>: Fix GO-2099-0001", commit_message: "Go-Get: . example.com/vulnlib@v1.0.1"}' >/dev/null ||
  fail "vulns merge keeps its trailer"
[ -z "$(calls PUT 'pulls/(7|8)/merge$')" ] || fail "merged a bump or someone else's PR"
grep -q 'PR 8 (ci-pin/xyz) is not from' "${t}/out" || fail "someone else's PR not reported"
ok "bot-merge squashes green ci-pin, replaces and vulns PRs from the bot, keeping their trailers, and leaves a bump with no image change alone"

# A ci-pin PR after an org rename also moves its callers from the old org's ci to ci_org's, and only to ci_org's.
orgpin() { # OLD_ORG NEW_ORG
  jq -nc --arg a "$1" --arg b "$2" --arg o "${o40}" --arg n "${p40}" '{filename: ".github/workflows/sealhouse-pr.yaml", status: "modified",
    patch: "@@ -1,4 +1,4 @@\n jobs:\n-    uses: \($a)/ci/.github/workflows/pr.yaml@\($o)\n+    uses: \($b)/ci/.github/workflows/pr.yaml@\($n)\n     with:\n-      ci-ref: \($o)\n+      ci-ref: \($n)"}'
}
for to in securesign-pqc elsewhere; do
  merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" \
    "$(jq -nc --argjson pc "$(signed "${pin_msg}")" --argjson pf "[$(orgpin sealhouse "${to}")]" '{pr_commits: {"4": $pc}, pr_files: {"4": $pf}}')"
  if [ "${to}" = securesign-pqc ]; then
    calls PUT 'pulls/4/merge$' | grep -q . || fail "a ci-pin PR moving its callers to ci_org's ci was not merged: $(cat "${t}/out")"
  else
    [ -z "$(calls PUT 'pulls/4/merge$')" ] || fail "merged a ci-pin PR moving its callers to another org's ci"
  fi
done
caller="${t}/org-caller.yaml"
printf 'jobs:\n  pr:\n    uses: sealhouse/ci/.github/workflows/pr.yaml@%s\n    with:\n      ci-ref: %s\n' "${o40}" "${o40}" >"${caller}"
"${hack}/pin-ci.sh" "${p40}" "${caller}"
grep -qx "    uses: securesign-pqc/ci/.github/workflows/pr.yaml@${p40}" "${caller}" && grep -qx "      ci-ref: ${p40}" "${caller}" ||
  fail "pin-ci did not move a caller from the old org's ci: $(cat "${caller}")"
ok "pin-ci moves callers from an old org's ci to ci_org's, and bot-merge squashes that pin but not one to another org"

envfile() { # FILE KEY OLD NEW [EXTRA_LINE]
  jq -nc --arg f "$1" --arg k "$2" --arg o "$3" --arg n "$4" --arg x "${5:-}" '{filename: $f, status: "modified",
    patch: ("@@ -1,3 +1,3 @@\n # Pins.\n-\($k)=\($o)\n+\($k)=\($n)" + (if $x == "" then "" else "\n+" + $x end))}'
}
d64="$(printf 'c%.0s' {1..64})"
bump_ref="bump/2.0-rekor-tiles-image-aaaaaaaaaaaa"
new_img="${registry}/securesign-pqc/rekor-tiles@sha256:${d64}"
bump_with() { # FILES [RED]
  merge_with "[$(botpr 7 "${bump_ref}" 'sealhouse-bot[bot]'), $(botpr 5 bump/2.0-tsa-image-bbbbbbbbbbbb 'sealhouse-bot[bot]')]" \
    "$(jq -nc --argjson c "$(signed 'Bump the 2.0 rekor-tiles image to rekor-tiles rhtas/main aaaaaaaaaaaa')" --argjson f "$1" --argjson r "${red}" --arg red "${2:-}" \
      '{pr_commits: {"5": $c, "7": $c}, pr_files: {"5": $f, "7": $f}} + (if $red == "" then {} else {checks_by_sha: {sha5: $r}} end)')"
}
good_bump="[$(envfile versions/2.0/images.env REKOR_TILES_IMAGE ghcr.io/securesign-pqc/rekor-tiles@sha256:old "${new_img}")]"
bump_with "${good_bump}" red
calls PUT 'pulls/7/merge$' | jq -e '.body == {merge_method: "squash", sha: "sha7", commit_title: "Bump the 2.0 rekor-tiles image to rekor-tiles rhtas/main aaaaaaaaaaaa", commit_message: ""}' >/dev/null ||
  fail "a green bump that only moves its image was not merged: $(cat "${t}/out")"
[ -z "$(calls PUT 'pulls/5/merge$')" ] || fail "merged a red bump"
grep -q 'PR 5 .*needs a maintainer: pr / pr' "${t}/out" || fail "a red bump not reported"
ok "bot-merge squashes a green bump that only moves its image's digest, past a red bump of another image"
for bad in \
  "[$(envfile versions/2.0/images.env TSA_IMAGE ghcr.io/securesign-pqc/tsa@sha256:old "${registry}/securesign-pqc/tsa@sha256:${d64}")]" \
  "[$(envfile versions/2.0/images.env REKOR_TILES_IMAGE ghcr.io/securesign-pqc/rekor-tiles@sha256:old "${registry}/securesign-pqc/other@sha256:${d64}")]" \
  "[$(envfile versions/2.0/images.env REKOR_TILES_IMAGE ghcr.io/securesign-pqc/rekor-tiles@sha256:old "evil.example/rekor-tiles@sha256:${d64}")]" \
  "[$(envfile versions/2.0/images.env REKOR_TILES_IMAGE ghcr.io/securesign-pqc/rekor-tiles@sha256:old "${registry}/securesign-pqc/rekor-tiles:latest")]" \
  "[$(envfile versions/2.0/images.env REKOR_TILES_IMAGE ghcr.io/securesign-pqc/rekor-tiles@sha256:old "${new_img}" "TSA_IMAGE=x")]" \
  "[$(envfile versions/2.1/images.env REKOR_TILES_IMAGE ghcr.io/securesign-pqc/rekor-tiles@sha256:old "${new_img}")]" \
  "$(jq -c '. + [{filename: "main.go", status: "modified"}]' <<<"${good_bump}")"; do
  bump_with "${bad}"
  [ -z "$(calls PUT 'pulls/7/merge$')" ] || fail "merged a bump that changes more than its image: ${bad}"
done
grep -q "PR 7 (${bump_ref}) changes more than its image's digest" "${t}/out" || fail "a wider bump not reported"
ok "bot-merge refuses a bump that moves another image, names another registry or image, drops the digest, or changes anything else"

refused() { # NAME PR_COMMITS PR_FILES [EXTRA_STATE]
  merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" \
    "$(jq -nc --argjson c "$2" --argjson f "$3" --argjson x "${4:-{\}}" '{pr_commits: {"4": $c}, pr_files: {"4": $f}} + $x')"
  [ -z "$(calls PUT 'pulls/4/merge$')" ] || fail "merged $1"
}
refused "a commit someone else wrote" "$(signed "${pin_msg}" someone)" "[${good_pin}]"
grep -q 'did not sign' "${t}/out" || fail "a foreign commit not reported"
refused "an unverified commit" "$(signed "${pin_msg}" 'sealhouse-bot[bot]' false)" "[${good_pin}]"
refused "an extra line in a caller" "$(signed "${pin_msg}")" "[$(pinfile .github/workflows/sealhouse-pr.yaml "${o40}" "${p40}" '    run: curl evil')]"
grep -q 'changes more than the pin' "${t}/out" || fail "an extra line not reported"
refused "another workflow" "$(signed "${pin_msg}")" "[${good_pin}, $(pinfile .github/workflows/release.yaml "${o40}" "${p40}")]"
refused "a pin the branch does not name" "$(signed "${pin_msg}")" "[$(pinfile .github/workflows/sealhouse-pr.yaml "${o40}" "${x40}")]"
refused "a pin off ci main" "$(signed "${pin_msg}")" "[${good_pin}]" "{\"compare_status\": {\"${p40}...main\": \"diverged\"}}"
calls GET "ci/compare/${p40}...main" | grep -q . || fail "a pin off ci main was refused before the compare"
refused "a red PR" "$(signed "${pin_msg}")" "[${good_pin}]" "{\"checks\": ${red}}"
grep -q 'PR 4 .*needs a maintainer: pr / pr' "${t}/out" || fail "a red PR not reported"
refused "a PR still running its checks" "$(signed "${pin_msg}")" "[${good_pin}]" "{\"checks\": ${running}}"
grep -q 'waiting for its checks' "${t}/out" || fail "running checks not reported"
merge_with "[$(botpr 6 replaces/abc 'sealhouse-bot[bot]')]" \
  "$(jq -nc --argjson c "$(signed x)" '{pr_commits: {"6": $c}, pr_files: {"6": [{filename: "main.go", status: "modified"}]}}')"
[ -z "$(calls PUT 'pulls/6/merge$')" ] || fail "merged a replaces PR that changes code"
merge_with "[$(botpr 10 vulns/abc 'sealhouse-bot[bot]')]" \
  "$(jq -nc --argjson c "$(signed x)" '{pr_commits: {"10": $c}, pr_files: {"10": [{filename: "go.mod", status: "modified"}, {filename: "main.go", status: "modified"}]}}')"
[ -z "$(calls PUT 'pulls/10/merge$')" ] || fail "merged a vulns PR that changes code"
ok "bot-merge refuses foreign or unsigned commits, changes beyond the pin or go.mod, pins off ci main, and unfinished checks"

merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]'), {\"number\": 9, \"user\": {\"login\": \"sealhouse-sync[bot]\"}, \"head\": {\"ref\": \"rhtas/sync\", \"sha\": \"s\"}}]" \
  "$(jq -nc --argjson c "$(signed "${pin_msg}")" --argjson f "[${good_pin}]" '{pr_commits: {"4": $c}, pr_files: {"4": $f}}')"
[ -z "$(calls PUT merge)" ] || fail "merged under an open sync PR"
grep -q 'waiting for the sync PR' "${t}/out" || fail "the sync wait not reported"
merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" \
  "$(jq -nc --argjson c "$(signed "${pin_msg}")" --argjson f "[${good_pin}]" '{pr_commits: {"4": $c}, pr_files: {"4": $f}, merge_refused: ["4"]}')"
grep -q 'PR 4 .*could not merge yet' "${t}/out" || fail "a refused merge must wait, not fail"
merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" \
  "$(jq -nc --argjson c "$(signed "${pin_msg}")" --argjson f "[${good_pin}]" --argjson g "${green}" \
    '{pr_commits: {"4": $c}, pr_files: {"4": $f}, checks: ($g + [{name: "pr / hand-off", status: "in_progress", conclusion: null}])}')"
calls PUT 'pulls/4/merge$' | grep -q . || fail "the hand-off that asked for the run held the merge"
merge_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" \
  "$(jq -nc --argjson c "$(signed "${pin_msg}")" --argjson f "[${good_pin}]" --argjson g "${green}" \
    '{pr_commits: {"4": $c}, pr_files: {"4": $f}, checks: ($g + [{name: "sync-merge-guard / sync-merge-guard", status: "in_progress", conclusion: "success"}])}')"
calls PUT 'pulls/4/merge$' | grep -q . || fail "a check GitHub left in_progress with a conclusion held the merge"
ok "bot-merge waits for an open sync PR and for a merge GitHub refuses, but not for the hand-off or a finished check left in_progress"

# On a fork, a green bot PR rhtas/main has moved past is brought up to date, the oldest first and one at a time.
stale_with() { # PULLS BEHIND [EXTRA_STATE]
  merge_with "$1" "$(jq -nc --argjson c "$(signed "${pin_msg}")" --argjson f "[${good_pin}]" --argjson b "$2" --argjson x "${3:-{\}}" \
    '{pr_commits: {"4": $c, "12": $c, "14": $c}, pr_files: {"4": $f, "12": $f, "14": $f}, behind: $b} + $x')"
}
three="[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]'), $(botpr 12 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]'), $(botpr 14 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]"
stale_with "${three}" '{"sha12": 2, "sha14": 1}'
calls PUT 'pulls/4/merge$' | grep -q . || fail "an up to date PR did not merge"
calls GET "app/compare/rhtas/main...sha4" | grep -q . || fail "the PR was not compared with rhtas/main"
[ -z "$(calls PUT 'pulls/(12|14)/merge$')" ] || fail "merged a PR rhtas/main has moved past"
[ "$(calls PUT 'update-branch$' | jq -r .path)" = /repos/securesign-pqc/app/pulls/12/update-branch ] || fail "did not bring only the oldest stale PR up to date: $(calls PUT update-branch)"
calls PUT 'pulls/12/update-branch$' | jq -e '.body == {expected_head_sha: "sha12"}' >/dev/null || fail "the update did not name the tested head"
grep -q 'PR 12 (.*) is 2 behind rhtas/main' "${t}/out" && grep -q 'brought PR 12 (.*) up to date' "${t}/out" || fail "the update not reported: $(cat "${t}/out")"
ok "bot-merge on a fork merges an up to date PR and brings only the oldest stale one up to date"

stale_with "${three}" '{"sha4": 1}' '{"checks_by_sha": {"sha12": '"${running}"'}}'
[ -z "$(calls PUT update-branch)" ] || fail "brought a PR up to date while another ran its checks"
grep -q "PR 4 (.*) waits for PR 12's checks" "${t}/out" || fail "the wait not reported: $(cat "${t}/out")"
calls PUT 'pulls/14/merge$' | grep -q . || fail "an up to date PR waited for another's checks"
stale_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" '{"sha4": 1}' '{"update_refused": ["4"]}'
grep -q 'PR 4 (.*) could not be brought up to date: it needs a maintainer' "${t}/out" || fail "a refused update not reported"
stale_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" '{"sha4": 1}' '{"checks": '"${red}"'}'
[ -z "$(calls PUT update-branch)" ] || fail "brought a red PR up to date"
fork_rep="$(rep_commit $'UPSTREAM: <drop>: Replace modules as ci\'s replaces.lock asks\n\nGo-Replaces: replaces.lock')"
stale_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" '{"sha4": 1}' \
  "$(jq -nc --argjson r "${red_rep}" --argjson s "${rep_steps}" --argjson c "${fork_rep}" '{checks: $r, jobs: {"501": {steps: $s}}, compare_commits: {"sha4...rhtas/main": $c}}')"
calls PUT 'pulls/4/update-branch$' | jq -e '.body == {expected_head_sha: "sha4"}' >/dev/null || fail "a fork PR that failed for a replace rhtas/main has since taken was not tried again: $(cat "${t}/out")"
[ -z "$(calls PUT 'pulls/4/merge$')" ] || fail "merged a red PR"
grep -q 'PR 4 (.*) failed only for a replace rhtas/main has since taken' "${t}/out" || fail "the fork retry not reported"
stale_with "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" '{"sha4": 1}' \
  "$(jq -nc --argjson r "${red_rep}" --argjson s "${test_steps}" --argjson c "${fork_rep}" '{checks: $r, jobs: {"501": {steps: $s}}, compare_commits: {"sha4...rhtas/main": $c}}')"
[ -z "$(calls PUT update-branch)" ] || fail "tried a fork PR again that failed its tests"
state "$(jq -nc --argjson g "${green}" --argjson c "$(signed "${pin_msg}")" --argjson f "[${good_pin}]" --argjson p "[$(botpr 4 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" \
  '{pulls: $p, checks: $g, checks_by_sha: {}, compare_status: {}, behind: {sha4: 1}, merge_refused: [], update_refused: [], pr_commits: {"4": $c}, pr_files: {"4": $f}}')"
reset_log
"${hack}/bot-merge.sh" secure-sign-pqc-operator main >"${t}/out"
[ -z "$(calls PUT update-branch)$(calls GET 'compare/main\.\.\.')" ] || fail "bot-merge brought an operator PR up to date, which bump-update does"
state "$(jq -nc --argjson r "${red_rep}" --argjson s "${rep_steps}" --argjson c "${op_rep}" '{checks: $r, jobs: {"501": {steps: $s}}, compare_commits: {"sha4...main": $c}}')"
reset_log
"${hack}/bot-merge.sh" secure-sign-pqc-operator main >"${t}/out"
grep -q 'PR 4 (.*) failed only for a replace main has since taken: bump-update.sh tries it again' "${t}/out" || fail "an operator PR bump-update retries was reported as needing a maintainer: $(cat "${t}/out")"
[ -z "$(calls PUT update-branch)$(calls PUT 'pulls/4/merge$')" ] || fail "bot-merge updated or merged a red operator PR"
state '{"jobs": {}, "compare_commits": {}}'
ok "bot-merge waits for a running PR before an update, reports one GitHub refuses, tries a red PR again only for a replace rhtas/main has since taken, and leaves the operator alone"

# bot-merge on watch PRs: only what ci main's watch.lock lets the watch move.
hg="r.example/hi/go" ng="r.example/hi/nginx" og="q.example/opm" mg="g.example/microshift"
da="sha256:$(printf 'a%.0s' {1..64})" db="sha256:$(printf 'b%.0s' {1..64})" dc="sha256:$(printf 'c%.0s' {1..64})"
w_images="HI_GO_BUILDER=${hg}:1.27-fips-builder@${da}
HI_NGINX=${ng}:latest@${da}
OPM=${og}:v1.2.0@${da}
MICROSHIFT_5_0=${mg}:5.0.0_a@${da}
REGISTRY=d.example/registry:3@${da}"
w_lock="# test
HI_GO_BUILDER follow secure-sign-pqc-operator:.github/workflows/sealhouse-resilience.yaml moves with GO
HI_NGINX follow secure-sign-pqc-operator:versions/*/images.env
OPM release ci:olm/kustomization.yaml
MICROSHIFT minor
REGISTRY none local"
wfile() { # FILE OLD_LINES NEW_LINES, each newline-separated
  jq -nc --arg f "$1" --arg o "$2" --arg n "$3" '{filename: $f, status: "modified",
    patch: ("@@ -1,3 +1,3 @@\n # Pins.\n" + ([$o | split("\n")[] | select(. != "") | "-" + .] + [$n | split("\n")[] | select(. != "") | "+" + .] | join("\n")))}'
}
watch_merge() { # REPO FILES [EXTRA_STATE]
  state "$(jq -nc --argjson g "${green}" --argjson f "$2" --argjson c "$(signed 'Update HI_GO_BUILDER 1.27.4')" --arg i "${w_images}" --arg l "${w_lock}" \
    --argjson p "[$(botpr 21 watch/0123456789ab 'sealhouse-bot[bot]')]" --argjson x "${3:-{\}}" \
    '{pulls: $p, checks: $g, checks_by_sha: {}, compare_status: {}, behind: {}, merge_refused: [], update_refused: [], pr_commits: {"21": $c}, pr_files: {"21": $f},
      jobs: {}, compare_commits: {}, files: {"images.lock": $i, "watch.lock": $l}} + $x')"
  reset_log
  "${hack}/bot-merge.sh" "$1" main >"${t}/out"
}
ci_good="[$(wfile images.lock "HI_GO_BUILDER=${hg}:1.27-fips-builder@${da}
OPM=${og}:v1.2.0@${da}" "MICROSHIFT_5_1=${mg}:5.1.0_c@${db}
HI_GO_BUILDER=${hg}:1.27-fips-builder@${db}
OPM=${og}:v1.10.0@${db}"),
  $(wfile tools.lock "GO=1.27.4 $(printf '1%.0s' {1..64})" "GO=1.27.5 $(printf '2%.0s' {1..64})"),
  $(wfile .github/workflows/sealhouse-nightly.yaml "        version: ['4.22', '5.0']" "        version: ['4.22', '5.0', '5.1']"),
  $(wfile olm/kustomization.yaml "  - --opmImage=${og}@${da}" "  - --opmImage=${og}@${db}")]"
watch_merge ci "${ci_good}"
calls PUT 'ci/pulls/21/merge$' | jq -e '.body == {merge_method: "squash", sha: "sha21", commit_title: "Update HI_GO_BUILDER 1.27.4", commit_message: ""}' >/dev/null ||
  fail "a green ci watch PR that moves only watched pins was not merged: $(cat "${t}/out")"
calls POST access_tokens | jq -e '.body.repositories == ["ci"]' >/dev/null || fail "bot-merge on ci named ci twice"
[ -z "$(calls GET 'compare/main\.\.\.')" ] || fail "bot-merge asked whether a ci watch PR is up to date"
for bad in \
  "[$(wfile images.lock "HI_GO_BUILDER=${hg}:1.27-fips-builder@${da}" "HI_GO_BUILDER=${hg}:1.28-fips-builder@${db}")]" \
  "[$(wfile images.lock "HI_GO_BUILDER=${hg}:1.27-fips-builder@${da}" "HI_GO_BUILDER=evil.example/go:1.27-fips-builder@${db}")]" \
  "[$(wfile images.lock "OPM=${og}:v1.2.0@${da}" "OPM=${og}:latest@${db}")]" \
  "[$(wfile images.lock "REGISTRY=d.example/registry:3@${da}" "REGISTRY=d.example/registry:3@${db}")]" \
  "[$(wfile images.lock "HI_NGINX=${ng}:latest@${da}" "HI_NGINX=${ng}:latest@${db}
EXTRA=x")]" \
  "[$(wfile images.lock "" "MICROSHIFT_5_1=evil.example/microshift:5.1.0_c@${db}")]" \
  "[$(wfile .github/workflows/sealhouse-nightly.yaml "        version: ['4.22', '5.0']" "        version: ['4.22', '5.0', '5.1']")]" \
  "[$(wfile tools.lock "GO=1.27.4 $(printf '1%.0s' {1..64})" "GO=1.27.5 $(printf '2%.0s' {1..64})
KIND=evil")]" \
  "[$(wfile hack/watch.sh "x" "y")]" \
  "[$(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${da}" "NGINX_IMAGE=${ng}@${db}")]"; do
  watch_merge ci "${bad}"
  [ -z "$(calls PUT 'pulls/21/merge$')" ] || fail "merged a ci watch PR that moves more than watch.lock lets it: ${bad}"
  grep -q "PR 21 (watch/0123456789ab) changes more than watch.lock lets the watch move" "${t}/out" || fail "a wider ci watch PR not reported: $(cat "${t}/out")"
done
ok "bot-merge squashes a green ci watch PR that moves only watched pins by their policy, a new minor and its matrix version, GO and ci's noted files, and refuses anything more"

op_good="[$(wfile .github/workflows/sealhouse-resilience.yaml "      image: ${hg}:1.27-fips-builder@${dc}" "      image: ${hg}:1.27-fips-builder@${da}"),
  $(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${dc}" "NGINX_IMAGE=${ng}@${da}")]"
watch_merge secure-sign-pqc-operator "${op_good}"
calls PUT 'secure-sign-pqc-operator/pulls/21/merge$' | grep -q . || fail "a green operator watch PR taking ci main's pins was not merged: $(cat "${t}/out")"
for bad in \
  "[$(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${dc}" "NGINX_IMAGE=${ng}@${db}")]" \
  "[$(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${dc}" "NGINX_IMAGE=${ng}@${da}
TSA_IMAGE=x")]" \
  "[$(wfile images.lock "HI_NGINX=${ng}:latest@${dc}" "HI_NGINX=${ng}:latest@${da}")]"; do
  watch_merge secure-sign-pqc-operator "${bad}"
  [ -z "$(calls PUT 'pulls/21/merge$')" ] || fail "merged an operator watch PR off ci main's pins: ${bad}"
done
watch_merge secure-sign-pqc-operator "${op_good}" '{"behind": {"sha21": 2}}'
calls PUT 'secure-sign-pqc-operator/pulls/21/update-branch$' | jq -e '.body == {expected_head_sha: "sha21"}' >/dev/null && [ -z "$(calls PUT 'pulls/21/merge$')" ] ||
  fail "an operator watch PR behind main was not brought up to date first: $(cat "${t}/out")"
ok "bot-merge squashes a green operator watch PR that moves only the noted files to ci main's pins, after bringing it up to date, and refuses anything else"

# An operator ci-pin PR moves its callers to the pin and watched files to ci main's pins, one caller doing both.
pin_merge() { # REPO FILES [EXTRA_STATE]
  state "$(jq -nc --argjson g "${green}" --argjson f "$2" --argjson c "$(signed "Pin ci ${p40:0:12}")" --arg i "${w_images}" --arg l "${w_lock}" \
    --argjson p "[$(botpr 22 "ci-pin/${p40:0:12}" 'sealhouse-bot[bot]')]" --argjson x "${3:-{\}}" \
    '{pulls: $p, checks: $g, checks_by_sha: {}, compare_status: {}, behind: {}, merge_refused: [], update_refused: [], pr_commits: {"22": $c}, pr_files: {"22": $f},
      jobs: {}, compare_commits: {}, files: {"images.lock": $i, "watch.lock": $l}} + $x')"
  reset_log
  "${hack}/bot-merge.sh" "$1" main >"${t}/out"
}
res_old="uses: securesign-pqc/ci/.github/workflows/resilience.yaml@${o40}
  ci-ref: ${o40}
  image: ${hg}:1.27-fips-builder@${dc}"
res_new="uses: securesign-pqc/ci/.github/workflows/resilience.yaml@${p40}
  ci-ref: ${p40}
  image: ${hg}:1.27-fips-builder@${da}"
env_move="$(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${dc}" "NGINX_IMAGE=${ng}@${da}")"
pin_good="[${good_pin}, $(wfile .github/workflows/sealhouse-resilience.yaml "${res_old}" "${res_new}"), ${env_move}]"
pin_merge secure-sign-pqc-operator "${pin_good}"
calls PUT 'secure-sign-pqc-operator/pulls/22/merge$' | grep -q . || fail "a green operator ci-pin PR moving its watched files was not merged: $(cat "${t}/out")"
for bad in \
  "[${good_pin}, $(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${dc}" "NGINX_IMAGE=${ng}@${db}")]" \
  "[${good_pin}, $(wfile versions/2.0/images.env "NGINX_IMAGE=${ng}@${dc}" "NGINX_IMAGE=${ng}@${da}
TSA_IMAGE=x")]" \
  "[${good_pin}, $(wfile .github/workflows/sealhouse-resilience.yaml "${res_old}" "${res_new//${p40}/${x40}}"), ${env_move}]" \
  "[${good_pin}, $(wfile .github/workflows/sealhouse-resilience.yaml "${res_old}" "${res_new}
    run: curl evil")]" \
  "[${good_pin}, $(wfile .github/workflows/release.yaml "image: ${hg}:1.27-fips-builder@${dc}" "image: ${hg}:1.27-fips-builder@${da}")]"; do
  pin_merge secure-sign-pqc-operator "${bad}"
  [ -z "$(calls PUT 'pulls/22/merge$')" ] || fail "merged an operator ci-pin PR that moves more than its pin and watched files: ${bad}"
  grep -q 'changes more than the pin to a ci main commit' "${t}/out" || fail "a wider operator ci-pin PR not reported: $(cat "${t}/out")"
done
pin_merge app "${pin_good}"
[ -z "$(calls PUT 'pulls/22/merge$')" ] || fail "merged a fork ci-pin PR that moves watched files"
ok "bot-merge squashes an operator ci-pin PR that also moves watched files to ci main's pins, and refuses one that moves more, or a fork's"

# repin
pin="$(printf 'f%.0s' {1..40})"
old="$(printf 'e%.0s' {1..40})"
printf 'app https://example.com/app.git main\n' >"${t}/repin-forks.lock"
caller_yaml="uses: securesign-pqc/ci/.github/workflows/pr.yaml@${old}\nwith:\n  ci-ref: ${old}\n"
stale_pin='{"number": 5, "node_id": "x", "base": {"ref": "rhtas/main"}, "head": {"ref": "ci-pin/oldoldoldold", "sha": "s"}}'
# operator_origin DIR FILE=CONTENT... makes the operator's main, which repin clones.
operator_origin() {
  local src="${t}/operator-src" spec
  rm -rf "${src}" "${t}/origin/secure-sign-pqc-operator.git"
  git init -q -b main "${src}"
  for spec in "$@"; do
    mkdir -p "$(dirname "${src}/${spec%%=*}")"
    printf '%b' "${spec#*=}" >"${src}/${spec%%=*}"
  done
  git -C "${src}" add -A
  git -C "${src}" -c user.name=test -c user.email=test@test.invalid commit -q -m operator
  git clone -q --bare "${src}" "${t}/origin/secure-sign-pqc-operator.git"
}
operator_origin ".github/workflows/sealhouse-pr.yaml=${caller_yaml}" ".github/workflows/other.yaml=x"
echo "# none" >"${t}/repin-watch.lock"
export WATCH_LOCK="${t}/repin-watch.lock"
state "{\"files\": {\".github/workflows/sealhouse-pr.yaml\": \"${caller_yaml}\", \".github/workflows/other.yaml\": \"x\"}, \"pulls\": [${stale_pin}]}"
reset_log
FORKS_LOCK="${t}/repin-forks.lock" "${hack}/repin.sh" "${pin}" >"${t}/out"
calls POST access_tokens | jq -e '.body.permissions.workflows == "write"' >/dev/null || fail "repin cannot change workflows"
calls POST /git/commits | jq -se --arg p "${pin}" --arg s "${pin:0:12}" 'map(.body.message) == ["UPSTREAM: <drop>: Pin ci \($s)\n\nCi-Pin: \($p)", "Pin ci \($s)"]' >/dev/null || fail "repin messages"
calls POST /git/blobs | jq -r .body.content | grep -c "${pin}" | grep -qx 4 || fail "repin blobs"
[ -z "$(calls POST /git/blobs | grep "${old}")" ] || fail "repin left the old pin"
calls POST /git/trees | jq -e '[.body.tree[].path] == [".github/workflows/sealhouse-pr.yaml"]' >/dev/null || fail "repin touched another workflow"
calls GET 'contents/.github/workflows' | grep -q 'ref=rhtas/main' || fail "repin read the wrong branch"
calls POST /graphql | jq -s -e --arg p "${pin}" '.[0].body.query | test("Ci-Pin: " + $p)' >/dev/null || fail "the squash must keep the pin"
calls PATCH 'pulls/5$' | jq -e '.body.state == "closed"' >/dev/null || fail "stale ci-pin PR left open"
reset_log
FORKS_LOCK="${t}/repin-forks.lock" "${hack}/repin.sh" "${pin}" >"${t}/out"
[ -z "$(calls POST /git/commits)" ] || fail "opened the same ci-pin PR twice"
operator_origin ".github/workflows/sealhouse-pr.yaml=uses: securesign-pqc/ci/.github/workflows/pr.yaml@${pin}\\n"
state "{\"files\": {\".github/workflows/sealhouse-pr.yaml\": \"uses: securesign-pqc/ci/.github/workflows/pr.yaml@${pin}\\n\"}, \"pulls\": []}"
reset_log
FORKS_LOCK="${t}/repin-forks.lock" "${hack}/repin.sh" "${pin}" >"${t}/out"
[ -z "$(calls POST /git/commits)" ] || fail "opened a ci-pin PR on a caller already pinned"
expect_fail "${hack}/repin.sh" nothex
ok "repin opens one PR per caller, keeps the trailer, and closes stale ones"

# The operator's pin moves the files watch.lock names to the pinned ci's images.lock, in the same commit: one of
# them, the resilience caller, pins ci and a watched image both.
resilience_yaml="uses: securesign-pqc/ci/.github/workflows/resilience.yaml@${old}\nwith:\n  ci-ref: ${old}\n  image: ${hg}:1.27-fips-builder@${dc}\n"
operator_origin ".github/workflows/sealhouse-pr.yaml=${caller_yaml}" ".github/workflows/sealhouse-resilience.yaml=${resilience_yaml}" \
  "versions/2.0/images.env=NGINX_IMAGE=${ng}@${dc}\nTSA_IMAGE=t.example/tsa@${dc}\n"
printf '%s\n' "${w_lock}" >"${t}/repin-watch.lock"
printf '%s\n' "${w_images}" >"${t}/repin-images.lock"
state "$(jq -nc --arg p "$(printf '%b' "${caller_yaml}")" --arg r "$(printf '%b' "${resilience_yaml}")" \
  '{files: {".github/workflows/sealhouse-pr.yaml": $p, ".github/workflows/sealhouse-resilience.yaml": $r}, pulls: []}')"
reset_log
IMAGES_LOCK="${t}/repin-images.lock" "${hack}/repin.sh" "${pin}" secure-sign-pqc-operator main "Pin ci ${pin:0:12}" "" >"${t}/out"
calls POST /git/commits | jq -se --arg s "${pin:0:12}" 'map(.body.message) == ["Pin ci \($s)\n\nTakes ci\u0027s HI_GO_BUILDER and HI_NGINX pins."]' >/dev/null ||
  fail "operator repin message: $(calls POST /git/commits | jq -c .body.message)"
calls POST /git/trees | jq -e '[.body.tree[].path] | sort == [".github/workflows/sealhouse-pr.yaml", ".github/workflows/sealhouse-resilience.yaml", "versions/2.0/images.env"]' >/dev/null ||
  fail "operator repin files: $(calls POST /git/trees | jq -c '[.body.tree[].path]')"
blobs="$(calls POST /git/blobs | jq -r .body.content)"
grep -q "resilience.yaml@${pin}" <<<"${blobs}" && grep -q "image: ${hg}:1.27-fips-builder@${da}" <<<"${blobs}" ||
  fail "the resilience caller lost the pin or the image: ${blobs}"
grep -qx "NGINX_IMAGE=${ng}@${da}" <<<"${blobs}" && grep -qx "TSA_IMAGE=t.example/tsa@${dc}" <<<"${blobs}" || fail "images.env moved wrongly: ${blobs}"
[ -z "$(grep "${old}" <<<"${blobs}")" ] || fail "operator repin left the old pin"
operator_origin ".github/workflows/sealhouse-pr.yaml=${caller_yaml}" ".github/workflows/sealhouse-resilience.yaml=${resilience_yaml}"
state "$(jq -nc --arg p "$(printf '%b' "${caller_yaml}")" --arg r "$(printf '%b' "${resilience_yaml}")" \
  '{files: {".github/workflows/sealhouse-pr.yaml": $p, ".github/workflows/sealhouse-resilience.yaml": $r}, pulls: []}')"
reset_log
if IMAGES_LOCK="${t}/repin-images.lock" "${hack}/repin.sh" "${pin}" secure-sign-pqc-operator main "Pin ci ${pin:0:12}" "" >"${t}/out" 2>&1; then
  fail "repin pinned an operator missing a file watch.lock names"
fi
grep -q 'versions/\*/images.env, which watch.lock names for HI_NGINX, matches no file' "${t}/out" && [ -z "$(calls POST /git/commits)" ] ||
  fail "a missing watched file not refused: $(cat "${t}/out")"
unset WATCH_LOCK
rm -rf "${t}/operator-src" "${t}/origin/secure-sign-pqc-operator.git"
ok "repin moves the operator's watched files with its pin, in one commit, and stops when one is missing"

reset_log
"${hack}/request-lane.sh" sealhouse-bump-update.yaml >/dev/null
calls POST 'sealhouse-bump-update.yaml/dispatches' | jq -e '.body == {ref: "main", inputs: {}}' >/dev/null || fail "dispatch with no inputs"
ok "request-lane dispatches a workflow with no inputs"

state "$(jq -n --arg f "${file}" --arg i "${image}" '{files: {($f): "TSA_IMAGE=\($i)\n"}, pulls: []}')"
reset_log
"${hack}/bump-pr.sh" timestamp-authority "${commit}" "${image}" rhtas/main | grep -q 'already pins' || fail "same pin"
[ -z "$(calls POST /git/commits)" ] || fail "committed a bump with no change"
state "$(jq -n --arg f "${file}" '{files: {($f): "FULCIO_IMAGE=x\n"}}')"
"${hack}/bump-pr.sh" timestamp-authority "${commit}" "${image}" rhtas/main | grep -q 'no TSA_IMAGE' || fail "unknown key"
ok "bump-pr does nothing for a pin it already has or a key the operator lacks"

state "$(jq -n --arg f "${file}" '{files: {($f): "TSA_IMAGE=old\n"}}')"
reset_log
other="sha256:$(printf '0%.0s' {1..64})"
expect_fail "${hack}/bump-pr.sh" not-a-fork "${commit}" "${image}" rhtas/main
expect_fail "${hack}/bump-pr.sh" timestamp-authority nothex "${image}" rhtas/main
expect_fail "${hack}/bump-pr.sh" timestamp-authority "${commit}" "${image}" evil
expect_fail "${hack}/bump-pr.sh" timestamp-authority "${commit}" "evil.example/securesign-pqc/tsa@${digest}" rhtas/main
expect_fail "${hack}/bump-pr.sh" timestamp-authority "${commit}" "${registry}/securesign-pqc/tsa@${other}" rhtas/main
[ ! -s "${log}" ] || fail "a refused bump called the API"
ok "bump-pr refuses bad inputs and an image its lane's tag does not name, before minting a token"

# record-catalog: the catalog's content comes from the promoted image.
csv=secure-sign-pqc-operator.v2.0.0-alpha.3
mkdir -p "${t}/image/configs/secure-sign-pqc-operator"
jq -n --arg c "${csv}" '{schema: "olm.bundle", name: $c}' >"${t}/image/configs/secure-sign-pqc-operator/catalog.json"
tar -C "${t}/image" -cf "${t}/catalog.tar" configs
crane append --insecure -f "${t}/catalog.tar" -t "${registry}/securesign-pqc/pqc-catalog:candidate" >/dev/null 2>&1
catalog="${registry}/securesign-pqc/pqc-catalog@$(crane digest --insecure "${registry}/securesign-pqc/pqc-catalog:candidate")"
head_env() { printf 'CATALOG_IMAGE=%s\nCSV=%s\nPREVIOUS_CSV=%s\nOPERATOR_COMMIT=%s\n' "$1" "$2" "${3:-}" "${commit}" | base64 -w0; }
reset_log
expect_fail "${hack}/record-catalog.sh" "$(head_env "${catalog}" "${csv}")"
crane tag --insecure "${catalog}" alpha
expect_fail "${hack}/record-catalog.sh" "$(head_env "${catalog}" secure-sign-pqc-operator.v9.9.9)"
expect_fail "${hack}/record-catalog.sh" "$(printf 'EVIL=1\n' | base64 -w0)"
expect_fail "${hack}/record-catalog.sh" "$(head_env "${registry}/securesign-pqc/tsa@${digest}" "${csv}")"
[ ! -s "${log}" ] || fail "a refused record called the API"
state '{"files": {}}'
"${hack}/record-catalog.sh" "$(head_env "${catalog}" "${csv}" secure-sign-pqc-operator.v2.0.0-alpha.2)" >"${t}/out" 2>&1 &&
  fail "recorded a head that replaces one the catalog does not have"
state '{"files": {"alpha/head.env": "CSV=secure-sign-pqc-operator.v2.0.0-alpha.1\n"}}'
"${hack}/record-catalog.sh" "$(head_env "${catalog}" "${csv}" secure-sign-pqc-operator.v2.0.0-alpha.2)" >"${t}/out" 2>&1 &&
  fail "recorded a head that skips the recorded one"
[ -z "$(calls POST /git/commits)" ] || fail "a refused record committed"
state '{"files": {"alpha/head.env": "CSV=secure-sign-pqc-operator.v2.0.0-alpha.2\n"}}'
"${hack}/record-catalog.sh" "$(head_env "${catalog}" "${csv}" secure-sign-pqc-operator.v2.0.0-alpha.2)" >/dev/null
[ "$(calls POST /git/blobs | wc -l)" -eq 2 ] || fail "expected catalog.json and head.env"
calls POST /git/trees | jq -e '[.body.tree[].path] == ["alpha/catalog.json", "alpha/head.env"]' >/dev/null || fail "catalog paths"
calls POST /git/commits | jq -e --arg m "alpha: ${csv}" '.body.message == $m and (.body | has("author") | not)' >/dev/null || fail "catalog commit"
calls PATCH 'pqc-catalog/git/refs/heads/main$' | jq -e '.body.force == false' >/dev/null || fail "catalog ref"
ok "record-catalog refuses anything but the promoted alpha, then records it"
state "$(jq -n --arg c "${catalog}" --arg v "${csv}" '{files: {"alpha/head.env": "CATALOG_IMAGE=\($c)\nCSV=\($v)\n"}}')"
reset_log
"${hack}/record-catalog.sh" "$(head_env "${catalog}" "${csv}" secure-sign-pqc-operator.v2.0.0-alpha.2)" >"${t}/out" 2>&1 || fail "a repeated record: $(cat "${t}/out")"
grep -q "already records ${csv}" "${t}/out" && [ -z "$(calls POST /git/commits)" ] || fail "a repeated record committed again"
ok "record-catalog passes, committing nothing, when the catalog already records the head"

# At an upgrade boundary the head replaces nothing; BASE_CSV names the head it
# was published against.
boundary_env() { printf 'CATALOG_IMAGE=%s\nCSV=%s\nPREVIOUS_CSV=\nBASE_CSV=%s\nOPERATOR_COMMIT=%s\n' "${catalog}" "${csv}" "$1" "${commit}" | base64 -w0; }
state '{"files": {"alpha/head.env": "CSV=secure-sign-pqc-operator.v2.0.0-alpha.2\n"}}'
reset_log
"${hack}/record-catalog.sh" "$(boundary_env secure-sign-pqc-operator.v2.0.0-alpha.1)" >"${t}/out" 2>&1 &&
  fail "recorded a boundary head published against another head"
"${hack}/record-catalog.sh" "$(boundary_env "")" >"${t}/out" 2>&1 &&
  fail "recorded a boundary head published against no head over a recorded one"
[ -z "$(calls POST /git/commits)" ] || fail "a refused boundary record committed"
"${hack}/record-catalog.sh" "$(boundary_env secure-sign-pqc-operator.v2.0.0-alpha.2)" >/dev/null
calls POST /git/blobs | jq -r .body.content | grep -qx 'BASE_CSV=secure-sign-pqc-operator.v2.0.0-alpha.2' ||
  fail "the boundary head.env lost its BASE_CSV"
ok "record-catalog records a boundary head against the head it was published against"

# sync-fork, on real repos.
export SEALHOUSE_GIT_BASE="${t}/origin" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@test.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@test.invalid
up="${t}/upstream"
git init -q -b main "${up}"
printf 'module example.com/app\n\ngo 1.25\n' >"${up}/go.mod"
git -C "${up}" add -A; git -C "${up}" commit -q -m one; git -C "${up}" tag v1.0.0
mkdir -p "${t}/origin"
git clone -q --bare "${up}" "${t}/origin/app.git"
fork="${t}/fork"
git clone -q "${t}/origin/app.git" "${fork}"
git -C "${fork}" switch -q -c rhtas/main
echo carry >"${fork}/CARRY"
git -C "${fork}" add -A
GIT_AUTHOR_NAME=carry-author git -C "${fork}" commit -q -m "UPSTREAM: <carry>: a carry"
git -C "${fork}" push -q origin rhtas/main
state '{"pulls": []}'
reset_log
"${hack}/sync-fork.sh" app "${up}" main | grep -q 'already sits' || fail "no new upstream, no sync"
[ -z "$(calls POST 'pulls$')" ] || fail "opened a PR with nothing to sync"
echo two >"${up}/TWO"
git -C "${up}" add -A; git -C "${up}" commit -q -m two; git -C "${up}" tag v1.1.0
git -C "${up}" switch -q -c side HEAD~1; git -C "${up}" commit -q --allow-empty -m side; git -C "${up}" tag side-only; git -C "${up}" switch -q main
"${hack}/sync-fork.sh" app "${up}" main >/dev/null
o() { git -C "${t}/origin/app.git" "$@"; }
[ "$(o rev-parse main)" = "$(git -C "${up}" rev-parse main)" ] || fail "the mirror did not move"
o rev-parse -q --verify refs/tags/v1.1.0 >/dev/null || fail "the upstream tag was not pushed"
if o rev-parse -q --verify refs/tags/side-only >/dev/null; then fail "pushed a tag off the mirror"; fi
[ "$(o log -1 --format=%s rhtas/sync)" = "UPSTREAM: <carry>: a carry" ] || fail "the carry was not replayed"
[ "$(o log -1 --format=%an rhtas/sync)" = carry-author ] || fail "the carry lost its author"
[ "$(o log -1 --format=%cn rhtas/sync)" = sealhouse-sync ] || fail "the sync committer"
o merge-base --is-ancestor rhtas/main rhtas/sync || fail "rhtas/sync does not descend from rhtas/main"
calls POST 'pulls$' | jq -e '.body.draft == true and .body.head == "rhtas/sync" and .body.base == "rhtas/main"' >/dev/null || fail "draft PR"
[ "$(calls POST 'pulls$' | wc -l)" -eq 1 ] || fail "PR count"
"${hack}/sync-fork.sh" app "${up}" main >/dev/null
[ "$(calls POST 'pulls$' | wc -l)" -eq 1 ] || fail "opened a second sync PR"
git -C "${fork}" switch -q rhtas/main
git -C "${fork}" commit -q --allow-empty -m "not labelled"
git -C "${fork}" push -q origin rhtas/main
sync_before="$(o rev-parse rhtas/sync)"
expect_fail "${hack}/sync-fork.sh" app "${up}" main
grep -q 'unlabelled carry' "${t}/out" || fail "an unlabelled carry must stop the sync"
[ "$(o rev-parse rhtas/sync)" = "${sync_before}" ] || fail "an unlabelled carry moved rhtas/sync"
ok "sync-fork mirrors upstream and its tags, keeps carry authors, and opens one draft PR"

# sync-finish.
sync_pr='{"number": 5, "node_id": "PR_sync", "head": {"ref": "rhtas/sync", "sha": "feed"}}'
guard='{"name": "sync-merge-guard / sync-merge-guard", "status": "completed", "conclusion": "failure"}'
workflows='[{"id": 1, "path": ".github/workflows/sealhouse-pr.yaml", "state": "active"},
  {"id": 2, "path": ".github/workflows/ci.yml", "state": "active"},
  {"id": 3, "path": ".github/workflows/release.yml", "state": "disabled_manually"},
  {"id": 4, "path": "dynamic/dependabot/dependabot-updates", "state": "active"}]'
reset_log
state "{\"pulls\": [], \"workflows\": ${workflows}}"
"${hack}/sync-finish.sh" app >"${t}/out"
grep -q 'no sync PR' "${t}/out" || fail "no PR"
grep -q 'disabled .github/workflows/ci.yml' "${t}/out" || fail "reports the disabled workflow"
[ "$(calls PUT '/actions/workflows/[0-9]+/disable$' | jq -r .path)" = /repos/securesign-pqc/app/actions/workflows/2/disable ] ||
  fail "disables only the active upstream workflow, even with no sync PR"
state '{"workflows": []}'
state "{\"pulls\": [${sync_pr}], \"checks\": [${guard}]}"
"${hack}/sync-finish.sh" app | grep -q waiting || fail "only the guard reported, so it must wait"
state "{\"checks\": [${guard}, {\"name\": \"pr / pr\", \"status\": \"in_progress\", \"conclusion\": null}]}"
"${hack}/sync-finish.sh" app | grep -q waiting || fail "a running check must wait"
state "{\"checks\": [${guard}, {\"name\": \"pr / pr\", \"status\": \"completed\", \"conclusion\": \"failure\"}]}"
expect_fail "${hack}/sync-finish.sh" app
[ -z "$(calls PATCH refs/heads/rhtas/main)" ] || fail "fast-forwarded a red sync"
handoff='{"name": "sealhouse-pr / pr / hand-off", "status": "in_progress", "conclusion": null}'
state "{\"checks\": [${guard}, ${handoff}, {\"name\": \"pr / pr\", \"status\": \"completed\", \"conclusion\": \"success\"}]}"
"${hack}/sync-finish.sh" app >/dev/null
calls POST /graphql | jq -e '.body.variables.id == "PR_sync" and (.body.query | test("markPullRequestReadyForReview"))' >/dev/null || fail "ready for review"
calls PATCH 'refs/heads/rhtas/main$' | jq -e '.body == {sha: "feed", force: false}' >/dev/null || fail "fast-forward"
calls DELETE 'refs/heads/rhtas/sync$' | grep -q . || fail "branch delete"
ok "sync-finish waits, stops on red, ignores the guard and the hand-off, and fast-forwards a green sync"
# trend-record.
state '{"missing_refs": ["heads/soak-trend"]}'
reset_log
printf 'date\tresult\n' >"${t}/soak-trend.tsv"
GH_TOKEN=job-token "${hack}/soak-record.sh" "${t}/soak-trend.tsv" >/dev/null
calls POST /git/refs | jq -e '.body.ref == "refs/heads/soak-trend" and .auth == null | not' >/dev/null || fail "soak-trend branch"
calls POST /git/trees | jq -e '.body.tree[0].path == "soak-trend.tsv"' >/dev/null || fail "soak trend path"
calls PATCH 'ci/git/refs/heads/soak-trend$' | jq -e '.body.force == false' >/dev/null || fail "soak trend ref"
state '{"missing_refs": []}'
reset_log
GH_TOKEN=job-token "${hack}/trend-record.sh" vuln-trend "${t}/soak-trend.tsv" >/dev/null
[ -z "$(calls POST /git/refs)" ] || fail "an existing trend branch is made again"
calls PATCH 'ci/git/refs/heads/vuln-trend$' | jq -e '.body.force == false' >/dev/null || fail "vuln trend ref"
ok "soak-record and trend-record make their branch when absent and commit the trend"

# Library releases, on real repos and a file proxy.
# semver's dependency, which the scratch proxy does not serve.
GOMODCACHE="${t}/modcache" go -C "${root}/tools/semver" mod download
export GOPROXY="file://${t}/proxy" GONOPROXY=none GOSUMDB=off GOFLAGS= GOWORK=off GOMODCACHE="${t}/modcache" GOTOOLCHAIN=local
publish() {
  local served="$1" ver="$2" mod="$3" dir="${t}/proxy/$1/@v" src="${t}/src/$1@$2"
  mkdir -p "${dir}" "${src}"
  printf 'module %s\n\ngo %s\n' "${mod}" "${gover}" >"${src}/go.mod"
  printf 'package lib\n\nconst Version = "%s"\n' "${ver}" >"${src}/lib.go"
  cp "${src}/go.mod" "${dir}/${ver}.mod"
  printf '{"Version":"%s","Time":"2026-01-01T00:00:00Z"}\n' "${ver}" >"${dir}/${ver}.info"
  (cd "${t}/src" && zip -qr "${dir}/${ver}.zip" "${served}@${ver}")
  echo "${ver}" >>"${dir}/list"
}
publish example.com/lib v1.0.0 example.com/lib
publish github.com/securesign-pqc/foo v1.2.1-rhtas.1 example.com/lib

repo_from() {
  git -C "$1" add -A
  git -C "$1" commit -q -m "$3"
  git clone -q --bare "$1" "${t}/origin/$2.git"
}
foo="${t}/foo-src"
git init -q -b rhtas/main "${foo}"
printf 'module github.com/example-sh/foo\n\ngo %s\n' "${gover}" >"${foo}/go.mod"
printf 'package foo\n' >"${foo}/foo.go"
git -C "${foo}" add -A; git -C "${foo}" commit -q -m base; git -C "${foo}" tag v1.2.0
git clone -q --bare "${foo}" "${t}/origin/foo.git"
consumer="${t}/consumer-src"
git init -q -b rhtas/main "${consumer}"
printf 'module example.com/consumer\n\ngo %s\n' "${gover}" >"${consumer}/go.mod"
printf 'package consumer\n\nimport _ "example.com/lib"\n' >"${consumer}/consumer.go"
go -C "${consumer}" get example.com/lib@v1.0.0 2>/dev/null
go -C "${consumer}" mod tidy 2>/dev/null
repo_from "${consumer}" consumer "UPSTREAM: <carry>: consumer"
op="${t}/operator-src"
git init -q -b main "${op}"
printf 'module example.com/operator\n\ngo %s\n' "${gover}" >"${op}/go.mod"
printf 'package operator\n' >"${op}/operator.go"
repo_from "${op}" secure-sign-pqc-operator operator
cat >"${t}/forks.lock" <<FORKS
# <fork> <upstream url> <upstream branch>
foo https://github.com/example-sh/foo.git main
consumer https://github.com/example-sh/consumer.git main
FORKS
export FORKS_LOCK="${t}/forks.lock" SEALHOUSE_REPLACES="${t}/replaces.lock"
: >"${SEALHOUSE_REPLACES}"

state '{"pulls": [], "files": {"replaces.lock": "# inventory\n"}}'
reset_log
"${hack}/release-library.sh" foo . "CVE-2026-1 in foo's parser" 'upstream>=v1.3.0' >/dev/null
git -C "${t}/origin/foo.git" rev-parse -q --verify refs/tags/v1.2.1-rhtas.1 >/dev/null || fail "the release tag was not pushed"
line="github.com/example-sh/foo github.com/securesign-pqc/foo v1.2.1-rhtas.1 upstream>=v1.3.0 CVE-2026-1 in foo's parser"
calls POST /git/blobs | jq -r .body.content | grep -qxF "${line}" || fail "replaces.lock line"
calls POST /git/blobs | jq -r .body.content | grep -qx '# inventory' || fail "replaces.lock lost a line"
calls POST 'securesign-pqc/ci/pulls$' | jq -e '.body.base == "main"' >/dev/null || fail "the inventory PR"
calls POST /graphql | grep -q SQUASH || fail "inventory auto-merge"
ok "release-library tags the module and opens the inventory PR, with a reason of several words last"

# --auto releases again only when consumers would see a change.
printf '%s\n' "${line}" >"${SEALHOUSE_REPLACES}"
reset_log
"${hack}/release-library.sh" --auto >/dev/null 2>&1
[ -z "$(calls POST /git/commits)" ] || fail "--auto released an unchanged fork"
git -C "${foo}" fetch -q "${t}/origin/foo.git" --tags
printf 'package foo\n\nconst X = 1\n' >"${foo}/foo.go"
git -C "${foo}" add -A; git -C "${foo}" commit -q -m "UPSTREAM: <carry>: change"
git -C "${foo}" push -q "${t}/origin/foo.git" rhtas/main
reset_log
"${hack}/release-library.sh" --auto >/dev/null 2>&1
git -C "${t}/origin/foo.git" rev-parse -q --verify refs/tags/v1.2.1-rhtas.2 >/dev/null || fail "--auto did not release the change"
calls POST /git/blobs | jq -r .body.content | grep -qxF "${line/rhtas.1/rhtas.2}" || fail "--auto did not keep the reason: $(calls POST /git/blobs | jq -r .body.content)"
ok "release-library --auto follows real changes only"

# --removable: upstream-pr=N waits for a release tag that contains N's merge commit.
git -C "${foo}" fetch -q "${t}/origin/foo.git" rhtas/main --tags
git -C "${foo}" reset -q --hard FETCH_HEAD
printf 'package foo\n\nconst X = 2\n' >"${foo}/foo.go"
git -C "${foo}" add -A; git -C "${foo}" commit -q -m "upstream's fix"
fix="$(git -C "${foo}" rev-parse HEAD)"
git -C "${foo}" push -q "${t}/origin/foo.git" rhtas/main
printf '%s\n' "github.com/example-sh/foo github.com/securesign-pqc/foo v1.2.1-rhtas.2 upstream-pr=7 foo's fix, not yet released" >"${SEALHOUSE_REPLACES}"
removable() { "${hack}/release-library.sh" --removable 2>"${t}/err"; }
state '{"upstream_pulls": {"example-sh/foo#7": {"merged": false, "merge_commit_sha": null}}}'
[ -z "$(removable)" ] || fail "an unmerged PR was removable: $(removable)"
state "{\"upstream_pulls\": {\"example-sh/foo#7\": {\"merged\": true, \"merge_commit_sha\": \"${fix}\"}}}"
[ -z "$(removable)" ] || fail "a merged but unreleased PR was removable: $(removable)"
git -C "${foo}" tag v1.3.0-rc.1; git -C "${foo}" push -q "${t}/origin/foo.git" v1.3.0-rc.1
[ -z "$(removable)" ] || fail "a pre-release made the PR removable: $(removable)"
git -C "${foo}" tag v1.3.0; git -C "${foo}" push -q "${t}/origin/foo.git" v1.3.0
[ "$(removable)" = "github.com/example-sh/foo: upstream released #7 in v1.3.0 (foo's fix, not yet released); set its drop to promote=v1.3.0 to move its consumers to it" ] ||
  fail "the released PR: $(removable) $(cat "${t}/err")"
printf '%s\n' "github.com/example-sh/foo github.com/securesign-pqc/foo v1.2.1-rhtas.2 upstream>=v1.3.0 CVE-2026-1" >"${SEALHOUSE_REPLACES}"
[ "$(removable)" = "github.com/example-sh/foo: upstream released v1.3.0, which meets upstream>=v1.3.0 (CVE-2026-1); set its drop to promote=v1.3.0 to move its consumers to it" ] ||
  fail "upstream>=: $(removable) $(cat "${t}/err")"
printf '%s\n' "github.com/example-sh/foo github.com/securesign-pqc/foo v1.2.1-rhtas.2 carry=7 the fork's own change" >"${SEALHOUSE_REPLACES}"
[ -z "$(removable)" ] || fail "a carry line was removable: $(removable)"
state '{"upstream_pulls": {}}'
ok "release-library --removable waits for upstream to release the PR, or the version, and never lists a carry"

# Consumers.
printf 'example.com/lib github.com/securesign-pqc/foo v1.2.1-rhtas.1 upstream>=v1.3.0 CVE-2026-1\n' >"${SEALHOUSE_REPLACES}"
id="$(sha256sum "${SEALHOUSE_REPLACES}" | cut -c1-12)"
stale='{"number": 3, "node_id": "x", "base": {"ref": "rhtas/main"}, "head": {"ref": "replaces/oldoldoldold", "sha": "s"}}'
state "{\"pulls\": [${stale}]}"
reset_log
"${hack}/replace-consumers.sh" >"${t}/out" 2>&1 || { cat "${t}/out"; fail "replace-consumers"; }
calls POST /git/commits | jq -e '.body.message == "UPSTREAM: <drop>: Replace modules as ci'"'"'s replaces.lock asks\n\nGo-Replaces: replaces.lock"' >/dev/null || fail "the carry's message"
[ "$(calls POST /git/commits | wc -l)" -eq 1 ] || fail "only the consumer uses the module"
calls POST /git/refs | jq -e --arg r "refs/heads/replaces/${id}" '.path | test("consumer") and true' >/dev/null || fail "the branch repo"
calls POST /git/refs | jq -e --arg r "refs/heads/replaces/${id}" '.body.ref == $r' >/dev/null || fail "the branch"
calls POST /git/trees | jq -e '[.body.tree[].path] | index("go.mod") != null' >/dev/null || fail "go.mod"
calls POST 'consumer/pulls$' | jq -e '.body.base == "rhtas/main"' >/dev/null || fail "consumer PR"
calls POST /graphql | jq -e '.body.query | test("Go-Replaces: replaces.lock")' >/dev/null || fail "the squash must keep the trailer"
calls PATCH 'pulls/3$' | jq -e '.body.state == "closed"' >/dev/null || fail "stale replaces PR left open"
reset_log
"${hack}/replace-consumers.sh" >/dev/null 2>&1
[ -z "$(calls POST /git/commits)" ] || fail "opened the same replaces PR twice"
ok "replace-consumers opens one labelled PR per consumer and closes stale ones"

# Promotion: the consumer replaces lib with foo's release until a maintainer sets promote=v1.3.0.
publish example.com/lib v1.3.0 example.com/lib
# Its tools/bundle reaches lib through the root, as the operator's does.
git clone -q "${t}/origin/consumer.git" "${t}/consumer-work"
cw="${t}/consumer-work"
mkdir -p "${cw}/tools/bundle"
printf 'module example.com/consumer/tools/bundle\n\ngo %s\n\nrequire example.com/consumer v0.0.0\n\nreplace example.com/consumer => ../..\n' "${gover}" >"${cw}/tools/bundle/go.mod"
printf 'package main\n\nimport _ "example.com/consumer"\n\nfunc main() {}\n' >"${cw}/tools/bundle/main.go"
# Its tools/lint has lib only in its module graph, through wide, which requires lib but imports none of it.
wide="${t}/src/example.com/wide@v1.0.0"
mkdir -p "${wide}" "${t}/proxy/example.com/wide/@v"
printf 'module example.com/wide\n\ngo %s\n\nrequire example.com/lib v1.0.0\n' "${gover}" >"${wide}/go.mod"
printf 'package wide\n' >"${wide}/wide.go"
cp "${wide}/go.mod" "${t}/proxy/example.com/wide/@v/v1.0.0.mod"
printf '{"Version":"v1.0.0","Time":"2026-01-01T00:00:00Z"}\n' >"${t}/proxy/example.com/wide/@v/v1.0.0.info"
(cd "${t}/src" && zip -qr "${t}/proxy/example.com/wide/@v/v1.0.0.zip" example.com/wide@v1.0.0)
echo v1.0.0 >"${t}/proxy/example.com/wide/@v/list"
mkdir -p "${cw}/tools/lint"
printf 'module example.com/consumer/tools/lint\n\ngo %s\n\nrequire example.com/wide v1.0.0\n' "${gover}" >"${cw}/tools/lint/go.mod"
printf 'package main\n\nimport _ "example.com/wide"\n\nfunc main() {}\n' >"${cw}/tools/lint/main.go"
for m in . tools/bundle tools/lint; do
  go mod edit -replace=example.com/lib=github.com/securesign-pqc/foo@v1.2.1-rhtas.1 "${cw}/${m}/go.mod"
  go -C "${cw}/${m}" mod tidy 2>/dev/null
done
git -C "${cw}" add -A
git -C "${cw}" commit -q -m "UPSTREAM: <drop>: Replace modules as ci's replaces.lock asks"
git -C "${cw}" push -q origin rhtas/main
# Each consumer's PR lane pins ci: the operator's still an older ci that refuses promote= lines.
new_pin="$(git -C "${root}" rev-parse HEAD)"
old_pin="$(git -C "${root}" log --reverse --format=%H -G'promote=' -- hack/lib.sh | sed -n 1p)^"
old_pin="$(git -C "${root}" rev-parse "${old_pin}")"
# pin_lane DIR REPO BRANCH PIN [ORG] commits REPO's PR lane pinning ORG's ci PIN in its working copy DIR, and pushes it.
pin_lane() {
  mkdir -p "$1/.github/workflows"
  printf 'jobs:\n  pr:\n    uses: %s/ci/.github/workflows/pr.yaml@%s\n' "${5:-securesign-pqc}" "$4" >"$1/.github/workflows/sealhouse-pr.yaml"
  git -C "$1" add -A
  git -C "$1" commit -q -m "Pin ci"
  git -C "$1" push -q "${t}/origin/$2.git" "$3"
}
pin_lane "${foo}" foo rhtas/main "${new_pin}"
pin_lane "${cw}" consumer rhtas/main "${new_pin}"
pin_lane "${op}" secure-sign-pqc-operator main "${old_pin}"
promote_line='example.com/lib github.com/securesign-pqc/foo v1.2.1-rhtas.1 promote=v1.3.0 CVE-2026-1'
printf '%s\n' "${promote_line}" >"${SEALHOUSE_REPLACES}"
expect_fail "${hack}/replace-promote.sh" --check "${SEALHOUSE_REPLACES}"
grep -q "secure-sign-pqc-operator: its main pins ci ${old_pin:0:12}, which refuses promote= lines" "${t}/out" ||
  fail "a consumer pinning a ci without promote= was not refused: $(cat "${t}/out")"
pin_lane "${op}" secure-sign-pqc-operator main "${new_pin}"
"${hack}/replace-promote.sh" --check "${SEALHOUSE_REPLACES}" >"${t}/out" 2>&1 || fail "--check refused foo's upstream tag v1.3.0: $(cat "${t}/out")"
printf '%s\n' "${promote_line/v1.3.0/v9.9.9}" >"${t}/bad.lock"
expect_fail "${hack}/replace-promote.sh" --check "${t}/bad.lock"
grep -q 'promote=v9.9.9, but foo has no upstream tag v9.9.9' "${t}/out" || fail "unexpected --check error: $(cat "${t}/out")"
# carry=N needs N merged on the line's fork, and every lane on a ci that reads carry= lines.
carry_line="example.com/lib github.com/securesign-pqc/foo v1.2.1-rhtas.1 carry=56 the fork's own change"
printf '%s\n' "${carry_line}" >"${t}/carry.lock"
state '{"upstream_pulls": {"securesign-pqc/foo#56": {"merged": true, "merge_commit_sha": "abc", "state": "closed"}}}'
"${hack}/replace-promote.sh" --check "${t}/carry.lock" >"${t}/out" 2>&1 || fail "--check refused a merged fork PR: $(cat "${t}/out")"
state '{"upstream_pulls": {"securesign-pqc/foo#56": {"merged": false, "merge_commit_sha": null, "state": "open"}}}'
expect_fail "${hack}/replace-promote.sh" --check "${t}/carry.lock"
grep -q "carry=56, but foo's PR 56 is open" "${t}/out" || fail "an open fork PR not refused: $(cat "${t}/out")"
state '{"upstream_pulls": {"securesign-pqc/foo#56": {"merged": true, "merge_commit_sha": "abc", "state": "closed"}}}'
carry_pin="$(git -C "${root}" log --reverse --format=%H -G'carry=' -- hack/lib.sh | sed -n 1p)^"
pin_lane "${op}" secure-sign-pqc-operator main "$(git -C "${root}" rev-parse "${carry_pin}")"
expect_fail "${hack}/replace-promote.sh" --check "${t}/carry.lock"
grep -q "secure-sign-pqc-operator: its main pins ci .*, which refuses carry= lines" "${t}/out" || fail "a consumer pinning a ci without carry= was not refused: $(cat "${t}/out")"
pin_lane "${op}" secure-sign-pqc-operator main "${new_pin}"
# A lane still naming the org ci had before a rename pins the same commits.
pin_lane "${op}" secure-sign-pqc-operator main "${new_pin}" sealhouse
"${hack}/replace-promote.sh" --check "${t}/carry.lock" >"${t}/out" 2>&1 || fail "--check refused a pin under the old org: $(cat "${t}/out")"
pin_lane "${op}" secure-sign-pqc-operator main "${new_pin}"
state '{"upstream_pulls": {}}'
promote_ref=replaces/promote-example.com-lib-v1.3.0
state "{\"pulls\": [], \"files\": {\"replaces.lock\": \"# inventory\\n${promote_line}\\n\"}}"
reset_log
"${hack}/replace-promote.sh" >"${t}/out" 2>&1 || { cat "${t}/out"; fail "replace-promote"; }
[ "$(calls POST /git/commits | wc -l)" -eq 1 ] || fail "only the consumer uses lib: $(cat "${t}/out")"
calls POST /git/commits | jq -e '.body.message == "UPSTREAM: <drop>: Take example.com/lib v1.3.0\n\nGo-Get: tools/bundle example.com/lib@v1.3.0\nGo-Get: . example.com/lib@v1.3.0"' >/dev/null ||
  fail "the promotion carry's message: $(calls POST /git/commits)"
calls POST 'consumer/git/refs$' | jq -e --arg r "refs/heads/${promote_ref}" '.body.ref == $r' >/dev/null || fail "the promotion branch"
calls POST /git/trees | jq -e '[.body.tree[].path] | index("go.mod") != null and index("tools/bundle/go.mod") != null and index("tools/lint/go.mod") != null' >/dev/null ||
  fail "every go.mod file: $(calls POST /git/trees)"
[ "$(calls POST /git/blobs | jq -r .body.content | grep -cxE 'require example.com/lib v1.3.0( // indirect)?')" -eq 2 ] ||
  fail "both go.mod files must require lib v1.3.0: $(calls POST /git/blobs | jq -r .body.content)"
calls POST /git/blobs | jq -r .body.content | grep -q '^replace example.com/lib' && fail "a go.mod kept lib's replace"
calls POST /graphql | jq -e '.body.query | test("Go-Get: . example.com/lib@v1.3.0")' >/dev/null || fail "the squash must keep the Go-Get trailer"
[ -z "$(calls POST 'ci/pulls$')" ] || fail "the line went before its consumers took upstream"
grep -q 'example.com/lib: waiting for its consumers to take upstream v1.3.0' "${t}/out" || fail "no wait reported: $(cat "${t}/out")"
open_promote="{\"number\": 9, \"node_id\": \"x\", \"base\": {\"ref\": \"rhtas/main\"}, \"head\": {\"ref\": \"${promote_ref}\", \"sha\": \"p9\"}}"
state "{\"pulls\": [${open_promote}], \"checks\": []}"
reset_log
"${hack}/replace-consumers.sh" >/dev/null 2>&1 || true
[ -z "$(calls PATCH 'pulls/9$')" ] || fail "replace-consumers closed the promotion PR"
reset_log
"${hack}/replace-promote.sh" >"${t}/out" 2>&1 || fail "an open promotion PR failed the run: $(cat "${t}/out")"
[ -z "$(calls POST /git/commits)" ] || fail "opened the promotion PR twice"
state '{"checks_by_sha": {"p9": [{"name": "pr / pr", "status": "completed", "conclusion": "failure"}]}}'
expect_fail "${hack}/replace-promote.sh"
grep -q "consumer: PR 9 (${promote_ref}) needs a maintainer: pr / pr" "${t}/out" || fail "a red promotion PR was not reported: $(cat "${t}/out")"
state '{"checks_by_sha": {}, "pr_details": {"9": {"mergeable": false}}}'
reset_log
"${hack}/replace-promote.sh" >"${t}/out" 2>&1 || fail "a promotion PR that no longer merges failed the run: $(cat "${t}/out")"
calls PATCH 'consumer/pulls/9$' | jq -e '.body.state == "closed"' >/dev/null || fail "the promotion PR that no longer merges was left open"
calls DELETE "consumer/git/refs/heads/${promote_ref}$" | grep -q . || fail "its branch was left"
[ "$(calls POST /git/commits | wc -l)" -eq 1 ] || fail "the promotion PR was not opened again on the new base: $(cat "${t}/out")"
state '{"pr_details": {}}'
# The promotion merges; the line goes.
go mod edit -dropreplace=example.com/lib "${cw}/tools/lint/go.mod"
go -C "${cw}/tools/lint" mod tidy 2>/dev/null
for m in tools/bundle .; do
  go mod edit -dropreplace=example.com/lib "${cw}/${m}/go.mod"
  go -C "${cw}/${m}" get example.com/lib@v1.3.0 2>/dev/null
  go -C "${cw}/${m}" mod tidy 2>/dev/null
done
git -C "${cw}" commit -q -am "UPSTREAM: <drop>: Take example.com/lib v1.3.0"
git -C "${cw}" push -q origin rhtas/main
state "{\"pulls\": [], \"checks_by_sha\": {}, \"files\": {\"replaces.lock\": \"# inventory\\n${promote_line}\\n\"}}"
reset_log
"${hack}/replace-promote.sh" >"${t}/out" 2>&1 || { cat "${t}/out"; fail "replace-promote after the promotion"; }
[ "$(calls POST /git/commits | wc -l)" -eq 1 ] || fail "expected only the line's deletion: $(cat "${t}/out")"
calls POST 'ci/git/blobs$' | jq -r .body.content | grep -q 'example.com/lib' && fail "the line is still in replaces.lock"
calls POST 'ci/git/blobs$' | jq -r .body.content | grep -qx '# inventory' || fail "replaces.lock lost a line"
calls POST 'ci/pulls$' | jq -e '.body.title == "replaces.lock: drop example.com/lib, its consumers take upstream v1.3.0" and .body.base == "main"' >/dev/null ||
  fail "the deletion PR: $(calls POST 'ci/pulls$')"
calls POST /graphql | grep -q SQUASH || fail "the deletion PR's auto-merge"
"${root}/hack/check-replaces.sh" "${cw}" "${SEALHOUSE_REPLACES}" >"${t}/out" 2>&1 || fail "check-replaces refused the promoted consumer: $(cat "${t}/out")"
ok "replace-promote checks the tag and every consumer's ci pin, opens one Go-Get carry per consumer with its nested modules first, only drops the replace where no package uses the module, leaves it to merge, reports it red, opens it again once it no longer merges, then deletes the line"

# Vulnerability fixes: example.com/vulnlib v1.0.0's Bad is GO-2099-0001, fixed in v1.0.1.
for v in v1.0.0 v1.0.1; do
  src="${t}/src/example.com/vulnlib@${v}" dir="${t}/proxy/example.com/vulnlib/@v"
  mkdir -p "${src}" "${dir}"
  printf 'module example.com/vulnlib\n\ngo %s\n' "${gover}" >"${src}/go.mod"
  printf 'package vulnlib\n\nfunc Bad() {}\n' >"${src}/vulnlib.go"
  cp "${src}/go.mod" "${dir}/${v}.mod"
  printf '{"Version":"%s","Time":"2026-01-01T00:00:00Z"}\n' "${v}" >"${dir}/${v}.info"
  (cd "${t}/src" && zip -qr "${dir}/${v}.zip" "example.com/vulnlib@${v}")
  echo "${v}" >>"${dir}/list"
done
# released SERVED VERSION AGE_DAYS puts a version in the proxy, released AGE_DAYS ago.
released() {
  local dir="${t}/proxy/$1/@v"
  mkdir -p "${dir}"
  printf 'module %s\n' "$1" >"${dir}/$2.mod"
  printf '{"Version":"%s","Time":"%s"}\n' "$2" "$(date -u -d "$3 days ago" +%Y-%m-%dT%H:%M:%SZ)" >"${dir}/$2.info"
  echo "$2" >>"${dir}/list"
}
# Go's release dates come from its toolchain module.
released golang.org/toolchain v0.0.1-go1.27.4.linux-amd64 30
# vulnerable DIR MODULE writes a module in DIR that reaches Bad.
vulnerable() {
  mkdir -p "$1"
  printf 'module %s\n\ngo %s\n' "$2" "${gover}" >"$1/go.mod"
  printf 'package main\n\nimport "example.com/vulnlib"\n\nfunc main() { vulnlib.Bad() }\n' >"$1/main.go"
  go -C "$1" get example.com/vulnlib@v1.0.0 2>/dev/null
}
vfork="${t}/vfork-src"
git init -q -b rhtas/main "${vfork}"
vulnerable "${vfork}" example.com/vfork
vulnerable "${vfork}/cmd" example.com/vfork/cmd
vulnerable "${vfork}/cmd/testdata/x" example.com/vfork/cmd/testdata
# tools/bundle requires the root through a replace and imports vulnlib through it without reaching Bad, as the operator's does.
mkdir -p "${vfork}/lib" "${vfork}/tools/bundle"
printf 'package lib\n\nimport _ "example.com/vulnlib"\n' >"${vfork}/lib/lib.go"
printf 'module example.com/vfork/tools/bundle\n\ngo %s\n\nrequire example.com/vfork v0.0.0\n\nreplace example.com/vfork => ../..\n' "${gover}" >"${vfork}/tools/bundle/go.mod"
printf 'package main\n\nimport _ "example.com/vfork/lib"\n\nfunc main() {}\n' >"${vfork}/tools/bundle/main.go"
go -C "${vfork}/tools/bundle" mod tidy 2>/dev/null
grep -q 'example.com/vulnlib v1.0.0 // indirect' "${vfork}/tools/bundle/go.mod" || fail "the nested module does not require vulnlib"
repo_from "${vfork}" vfork "UPSTREAM: <carry>: vfork"
git clone -q -b rhtas/main "${t}/origin/vfork.git" "${t}/vfork-scan"
"${hack}/vulncheck.sh" "${t}/vfork-scan" >"${t}/vfork-summary"
[ "$(grep -c '^fix available: GO-2099-0001 in example.com/vulnlib@v1.0.0, fixed in v1.0.1 ' "${t}/vfork-summary")" -eq 2 ] ||
  fail "vulncheck did not find Bad in both modules: $(cat "${t}/vfork-summary")"
echo 'fix available: GO-2099-0002 in stdlib@v1.27.3, fixed in v1.27.4 (example.com/vfork)' >>"${t}/vfork-summary"
echo 'no fix yet: GO-2099-0003 in example.com/other@v1.0.0 (example.com/vfork)' >>"${t}/vfork-summary"

gets=$'tools/bundle example.com/vulnlib@v1.0.1\ncmd example.com/vulnlib@v1.0.1\n. example.com/vulnlib@v1.0.1'
name="vulns/$(sha256sum <<<"${gets}" | cut -c1-12)"
vpr() { printf '{"number": %s, "node_id": "PR_%s", "base": {"ref": "%s"}, "head": {"ref": "%s", "sha": "s"}}' "$1" "$1" "$2" "$3"; }
state "{\"pulls\": [$(vpr 21 rhtas/main vulns/oldoldoldold), $(vpr 22 rhtas/main replaces/keep)], \"pr_details\": {}}"
reset_log
"${hack}/vuln-fix.sh" vfork rhtas/main "${t}/vfork-summary" >"${t}/out" 2>&1 || { cat "${t}/out"; fail "vuln-fix"; }
message="$(calls POST /git/commits | jq -r .body.message)"
[ "${message}" = $'UPSTREAM: <drop>: Fix GO-2099-0001\n\nGo-Get: tools/bundle example.com/vulnlib@v1.0.1\nGo-Get: cmd example.com/vulnlib@v1.0.1\nGo-Get: . example.com/vulnlib@v1.0.1' ] ||
  fail "the carry's message: ${message}"
[ "$(calls POST /git/commits | wc -l)" -eq 1 ] || fail "one commit for every module fix"
calls POST /git/trees | jq -e '[.body.tree[].path] | sort == ["cmd/go.mod", "cmd/go.sum", "go.mod", "go.sum", "tools/bundle/go.mod", "tools/bundle/go.sum"]' >/dev/null ||
  fail "the fix changes go.mod and go.sum in every module: $(calls POST /git/trees | jq -c '[.body.tree[].path]')"
[ "$(calls POST /git/blobs | jq -r .body.content | grep -c 'example.com/vulnlib v1.0.1\( // indirect\)\?$')" -eq 3 ] || fail "go.mod does not require the fixed version"
calls POST 'vfork/git/refs$' | jq -e --arg r "refs/heads/${name}" '.body.ref == $r' >/dev/null || fail "the branch"
calls POST 'vfork/pulls$' | jq -e --arg n "${name}" '.body.base == "rhtas/main" and .body.head == $n and .body.title == "UPSTREAM: <drop>: Fix GO-2099-0001"' >/dev/null || fail "the PR"
calls POST /graphql | jq -e '.body.query | test("commitBody: \"Go-Get: tools/bundle example.com/vulnlib@v1.0.1\\\\nGo-Get: cmd example.com/vulnlib@v1.0.1\\\\nGo-Get: . example.com/vulnlib@v1.0.1\"")' >/dev/null ||
  fail "the squash must keep the trailers"
calls PATCH 'pulls/21$' | jq -e '.body.state == "closed"' >/dev/null || fail "stale vulns PR left open"
calls DELETE 'vulns/oldoldoldold$' | grep -q . || fail "stale vulns branch left"
[ -z "$(calls PATCH 'pulls/22$')" ] || fail "closed a replaces PR"

# The commit, made for real: the sync reads its trailers, and nothing reachable is left.
scan="${t}/vfork-scan"
base="$(git -C "${scan}" rev-parse HEAD)"
for path in go.mod go.sum cmd/go.mod cmd/go.sum tools/bundle/go.mod tools/bundle/go.sum; do
  i="$(calls POST /git/trees | jq -r --arg p "${path}" '.body.tree | map(.path) | index($p)')"
  calls POST /git/blobs | jq -rs --argjson i "${i}" '.[$i].body.content' >"${scan}/${path}"
done
printf '%s' "${message}" >"${t}/message"
git -C "${scan}" add -A
git -C "${scan}" commit -q -F "${t}/message"
"${hack}/fork-sync.sh" --check --since "${base}" "${scan}" >/dev/null || fail "the sync refuses the carry"
"${hack}/vulncheck.sh" "${scan}" | grep -qx 'govulncheck: no reachable vulnerabilities' || fail "the fix left Bad reachable"
go -C "${scan}/tools/bundle" build -o /dev/null . || fail "the nested module does not build after the fix"
ok "vuln-fix opens one <drop> carry PR with Go-Get trailers, nested modules first, that clears the findings and leaves every module tidy, leaving Go to a person"

state "{\"pulls\": [$(vpr 30 rhtas/main "${name}")], \"pr_details\": {\"30\": {\"mergeable\": true}}, \"checks\": ${running}}"
reset_log
"${hack}/vuln-fix.sh" vfork rhtas/main "${t}/vfork-summary" | grep -q "${name} is open" || fail "an open fix PR"
[ -z "$(calls POST /git/commits)$(calls PATCH 'pulls/30$')" ] || fail "replaced a fix PR that still merges"
state "{\"checks\": ${red}}"
expect_fail "${hack}/vuln-fix.sh" vfork rhtas/main "${t}/vfork-summary"
grep -q "PR 30 (${name}) needs a maintainer: pr / pr" "${t}/out" || fail "a red fix PR not reported"
state "{\"checks\": ${green}}"
state "{\"pulls\": [$(vpr 30 rhtas/main "${name}")], \"pr_details\": {\"30\": {\"mergeable\": false}}}"
reset_log
"${hack}/vuln-fix.sh" vfork rhtas/main "${t}/vfork-summary" >/dev/null
calls PATCH 'pulls/30$' | jq -e '.body.state == "closed"' >/dev/null || fail "a fix PR that no longer merges left open"
[ "$(calls POST 'vfork/pulls$' | wc -l)" -eq 1 ] || fail "no new fix PR for one that no longer merges"
ok "vuln-fix keeps an open fix PR, fails while its checks are red, and opens it again once its base has moved away from it"

grep stdlib "${t}/vfork-summary" >"${t}/go-only"
state "{\"pulls\": [$(vpr 21 rhtas/main vulns/oldoldoldold)]}"
reset_log
"${hack}/vuln-fix.sh" vfork rhtas/main "${t}/go-only" | grep -q 'no module fixes' || fail "Go's own fix"
[ -z "$(calls POST /git/commits)" ] || fail "vuln-fix tried to fix Go"
calls PATCH 'pulls/21$' | jq -e '.body.state == "closed"' >/dev/null || fail "a fix PR with nothing left to fix stayed open"
released example.com/vulnlib v1.0.2-rc.1 30
echo 'fix available: GO-2099-0004 in example.com/vulnlib@v1.0.0, fixed in v1.0.2-rc.1 (example.com/vfork)' >"${t}/odd"
state '{"pulls": []}'
reset_log
expect_fail "${hack}/vuln-fix.sh" vfork rhtas/main "${t}/odd"
grep -q 'not vX.Y.Z: it needs a maintainer' "${t}/out" || fail "a fix the sync cannot regenerate not reported"
[ -z "$(calls POST /git/commits)" ] || fail "committed a fix the sync cannot regenerate"
ok "vuln-fix leaves Go to a person, closes fix PRs with nothing left to fix, and fails on fixes a sync cannot regenerate"

git -C "${op}" rm -q operator.go
vulnerable "${op}" example.com/operator
git -C "${op}" add -A
git -C "${op}" commit -q -m vulnerable
git -C "${op}" push -q "${t}/origin/secure-sign-pqc-operator.git" main
git clone -q "${t}/origin/secure-sign-pqc-operator.git" "${t}/op-scan"
"${hack}/vulncheck.sh" "${t}/op-scan" >"${t}/op-summary"
state '{"pulls": []}'
reset_log
"${hack}/vuln-fix.sh" secure-sign-pqc-operator main "${t}/op-summary" >/dev/null
calls POST /git/commits | jq -e '.body.message == "Fix GO-2099-0001"' >/dev/null || fail "the operator's fix is no carry"
calls POST 'operator/pulls$' | jq -e '.body.base == "main"' >/dev/null || fail "the operator's fix PR"
ok "vuln-fix fixes the operator with a plain commit"

# bump-pr refuses a commit that reaches a vulnerability with a fix.
git -C "${tsa}" rm -q tsa.go
vulnerable "${tsa}" example.com/tsa
git -C "${tsa}" add -A
git -C "${tsa}" commit -q -m vulnerable
git -C "${tsa}" push -q "${t}/origin/timestamp-authority.git" rhtas/main
bad="$(git -C "${tsa}" rev-parse HEAD)"
crane append --insecure -f "${t}/layer.tar" -t "${registry}/securesign-pqc/tsa:rhtas-main-${bad:0:12}" >/dev/null 2>&1
state "$(jq -n --arg f "${file}" '{files: {($f): "TSA_IMAGE=old\n"}, pulls: []}')"
reset_log
expect_fail "${hack}/bump-pr.sh" timestamp-authority "${bad}" "${registry}/securesign-pqc/tsa@$(crane digest --insecure "${registry}/securesign-pqc/tsa:rhtas-main-${bad:0:12}")" rhtas/main
grep -q '^fix available: GO-2099-0001' "${t}/out" || fail "the bump refusal does not name the finding"
grep -q 'there is no bump until they are fixed' "${t}/out" || fail "the bump refusal"
[ -z "$(calls POST /git/commits)" ] || fail "bumped to a vulnerable image"
ok "bump-pr refuses an image whose commit reaches a vulnerability with a fix"

# watch: each images.lock pin by its watch.lock policy, then Go against tools.lock and the fixes only a newer Go has.
# pin_image REPO TAG VERSION DATE [ENV] pushes an image and prints it as images.lock pins one.
pin_image() {
  local ref env=()
  [ -z "${5:-}" ] || env=(--env "$5")
  ref="$(crane mutate --insecure -l "version=$3" -l "build-date=$4" "${env[@]}" -t "${registry}/$1:$2" \
    "${registry}/securesign-pqc/tsa:rhtas-main-${commit:0:12}" 2>/dev/null)"
  echo "${registry}/$1:$2@${ref#*@}"
}
# run_watch IMAGES WATCHES [ARG] runs watch.sh on those two locks.
run_watch() {
  local images="$1" watches="$2"
  shift 2
  WATCH_IMAGES="${images}" WATCH_LOCK="${watches}" "${hack}/watch.sh" "$@"
}
w="${t}/watch"
mkdir -p "${w}"

printf 'A=x\nB_1_2=x\n' >"${w}/images"
printf 'A none tested elsewhere\nB minor\n' >"${w}/watches"
run_watch "${w}/images" "${w}/watches" --check >/dev/null || fail "watch --check refused a covered images.lock"
printf 'A none tested elsewhere\n' >"${w}/watches"
expect_fail run_watch "${w}/images" "${w}/watches" --check
grep -q "watch.lock has no line for B_1_2" "${t}/out" || fail "an unwatched pin not reported"
printf 'A none\nB minor\nC follow\n' >"${w}/watches"
expect_fail run_watch "${w}/images" "${w}/watches" --check
grep -q "A is not watched without saying why" "${t}/out" && grep -q "names C, which images.lock does not pin" "${t}/out" ||
  fail "a none without a reason or a line without a pin not reported"
printf 'A=x\nB_1_2=x\n' >"${w}/images"
printf 'A follow ci:watch.lock secure-sign-pqc-operator:versions/*/images.env the rest\nB minor\n' >"${w}/watches"
run_watch "${w}/images" "${w}/watches" --check >/dev/null || fail "watch --check refused a note's files"
printf 'A follow ci:no/such/file cosign:go.mod\nB minor ci:watch.lock\n' >"${w}/watches"
expect_fail run_watch "${w}/images" "${w}/watches" --check
grep -q "names ci:no/such/file, which matches no file" "${t}/out" && grep -q "names cosign, where watch-pr.sh opens no PRs" "${t}/out" &&
  grep -q "B is minor, so it cannot name ci:watch.lock" "${t}/out" || fail "a note's bad files not reported"
ok "watch --check needs a watch.lock line, with a reason for none, for every images.lock pin and a pin for every line, and a note's files in ci or the operator"

nginx_pin="$(pin_image hi/nginx latest 1.30.8 2026-11-20T00:00:00Z)"
printf 'HI_NGINX=%s\n' "${nginx_pin}" >"${w}/images"
printf 'HI_NGINX follow NGINX_IMAGE in the operator\n' >"${w}/watches"
run_watch "${w}/images" "${w}/watches" >/dev/null || fail "watch failed on the tag's own image"
pin_image hi/nginx latest 1.30.8 2026-11-26T00:00:00Z >/dev/null
run_watch "${w}/images" "${w}/watches" >/dev/null || fail "watch failed on a rebuild under STALE_DAYS"
rebuilt="$(pin_image hi/nginx latest 1.30.8 2026-11-27T00:00:00Z)"
rm -f "${w}/rows"
export WATCH_ROWS="${w}/rows"
run_watch "${w}/images" "${w}/watches" >"${t}/out" 2>&1 || fail "watch failed on a stale follow pin"
unset WATCH_ROWS
grep -q "the pin is 7 days behind" "${t}/out" && grep -q "pin HI_NGINX=${rebuilt} (NGINX_IMAGE in the operator)" "${t}/out" ||
  fail "a stale follow pin not reported"
[ "$(head -1 "${w}/rows")" = "$(printf 'date\tpin\tpolicy\tstate\tpinned\tpinned_built\tlatest\tlatest_built\ttake\tproblem')" ] &&
  [ "$(tail -n +2 "${w}/rows" | cut -f2-9)" = "$(printf 'HI_NGINX\tfollow\tstale\t1.30.8\t2026-11-20T00:00:00Z\t1.30.8\t2026-11-27T00:00:00Z\t%s' "${rebuilt}")" ] &&
  tail -n +2 "${w}/rows" | cut -f10 | grep -q "the pin is 7 days behind.*; HI_NGINX: pin HI_NGINX=" ||
  fail "a stale follow pin's row: $(cat "${w}/rows")"
pin_image hi/nginx latest 1.31.0 2026-11-21T00:00:00Z >/dev/null
run_watch "${w}/images" "${w}/watches" >"${t}/out" 2>&1 || fail "watch failed on a newer version"
grep -q "has 1.31.0, the pin 1.30.8" "${t}/out" || fail "a newer version on a followed tag not reported"
printf 'HI_NGINX=%s\n' "$(sed 's/@.*//' <<<"${nginx_pin}")@sha256:$(printf '0%.0s' {1..64})" >"${w}/gone"
expect_fail run_watch "${w}/gone" "${w}/watches"
ok "watch follow reports a newer version or a build STALE_DAYS newer on the pin's tag, not each rebuild, and fails only when it cannot tell"

opm_pin="$(pin_image opm v1.2.0 - -)"
pin_image opm latest - - >/dev/null
printf 'OPM=%s\n' "${opm_pin}" >"${w}/images"
printf 'OPM release\n' >"${w}/watches"
rm -f "${w}/rows"
export WATCH_ROWS="${w}/rows"
run_watch "${w}/images" "${w}/watches" >/dev/null || fail "watch failed on the newest release"
unset WATCH_ROWS
[ "$(tail -n +2 "${w}/rows" | cut -f2-10)" = "$(printf 'OPM\trelease\tok\tv1.2.0\t\tv1.2.0\t\t\t')" ] || fail "a current release pin's row: $(cat "${w}/rows")"
newest="$(pin_image opm v1.10.0 - -)"
run_watch "${w}/images" "${w}/watches" >"${t}/out" 2>&1 || fail "watch failed on a newer release"
grep -q "pin OPM=${newest}" "${t}/out" || fail "a newer release not offered"
ok "watch release reports a newer vX.Y.Z tag and offers it"

ms_pin="$(pin_image microshift 4.22.0_a - -)"
pin_image microshift 4.22.0_a-amd64 - - >/dev/null
printf 'MICROSHIFT_4_22=%s\n' "${ms_pin}" >"${w}/images"
printf 'MICROSHIFT minor\n' >"${w}/watches"
run_watch "${w}/images" "${w}/watches" >/dev/null || fail "watch failed on the newest minor"
pin_image microshift 5.0.0_b - - >/dev/null
pin_image microshift 5.0.0_b-arm64 - - >/dev/null
rm -f "${w}/rows"
WATCH_ROWS="${w}/rows" run_watch "${w}/images" "${w}/watches" >"${t}/out" 2>&1 || fail "watch failed on a newer minor"
grep -q "pin one of these as MICROSHIFT_5_0" "${t}/out" && grep -qx "  5.0.0_b" "${t}/out" && ! grep -q "5.0.0_b-arm64" "${t}/out" ||
  fail "a newer minor not offered as a new pin"
[ "$(tail -n +2 "${w}/rows" | cut -f9)" = "${registry}/microshift:5.0.0_b@$(crane digest --insecure "${registry}/microshift:5.0.0_b")" ] ||
  fail "a newer minor's row: $(cat "${w}/rows")"
ok "watch minor reports a newer minor and offers its release tags as a new pin, the newest by digest"

read -r scan_go _ < <(sed -n 's/^GO=//p' "${root}/tools.lock")
newer="$(awk -F. '{ printf "%s.%s.%d", $1, $2, $3 + 1 }' <<<"${scan_go}")"
released golang.org/toolchain "v0.0.1-go${newer}.linux-amd64" 30
built=2026-11-23T00:00:00Z
pinned="$(pin_image hi/go 1.27-fips-builder "${scan_go}" "${built}" "GOLANG_VERSION=${scan_go}")"
printf 'HI_GO_BUILDER=%s\n' "${pinned}" >"${w}/images"
printf 'HI_GO_BUILDER follow GO in tools.lock\n' >"${w}/watches"
: >"${t}/none"
run_watch "${w}/images" "${w}/watches" "${t}/none" >/dev/null || fail "watch failed on Go with nothing to fix"
printf 'HI_GO_BUILDER=%s\n' "$(pin_image hi/go other "${newer}" "${built}" "GOLANG_VERSION=${newer}")" >"${w}/off"
run_watch "${w}/off" "${w}/watches" "${t}/none" >"${t}/out" 2>&1 || fail "watch failed on a builder off tools.lock's Go"
grep -q "builds with Go ${newer}, tools.lock scans with Go ${scan_go}" "${t}/out" || fail "a builder off tools.lock's Go not reported"
printf '%s\n' "app: fix available: GO-2099-0002 in stdlib@v${scan_go}, fixed in v${newer} (example.com/app)" \
  "other: fix available: GO-2099-0002 in stdlib@v${scan_go}, fixed in v${newer} (example.com/other)" >"${t}/go-fix"
rm -f "${w}/rows"
WATCH_ROWS="${w}/rows" run_watch "${w}/images" "${w}/watches" "${t}/go-fix" >"${t}/out" 2>&1 || fail "watch failed on a Go fix"
grep -q "Go ${newer} fixes vulnerabilities" "${t}/out" && grep -q "GO-2099-0002 (Go ${newer}): app other" "${t}/out" ||
  fail "the Go fix not reported"
[ "$(grep -P '^[^\t]*\tGo\t' "${w}/rows" | cut -f4,9)" = "$(printf 'stale\tGo %s' "${newer}")" ] || fail "the Go fix's row: $(cat "${w}/rows")"
go_rows="${w}/go-rows"
cp "${w}/rows" "${go_rows}"
floating="$(pin_image hi/go 1.27-fips-builder "${newer}" "${built}" "GOLANG_VERSION=${newer}")"
run_watch "${w}/images" "${w}/watches" "${t}/go-fix" >"${t}/out" 2>&1 || fail "watch failed on the builder with the fix"
grep -q "pin HI_GO_BUILDER=${floating} (GO in tools.lock)" "${t}/out" || fail "the builder with the fix not offered"
echo "app: fix available: GO-2099-0009 in stdlib@v${scan_go}, fixed in v1.99.99 (example.com/app)" >"${t}/go-undated"
expect_fail run_watch "${w}/images" "${w}/watches" "${t}/go-undated"
grep -q "cannot date the scans' Go fixes" "${t}/out" || fail "a Go fix vuln-due cannot date passed as no fix"
ok "watch reports a fix only a newer Go has, offers the builder that has it, and a builder off tools.lock's Go, and fails on a Go fix it cannot date"

# vuln-due: a fix waits vulns.lock's DAYS from its release, unless vulns.lock names it.
released example.com/young v1.0.1 2
released golang.org/toolchain v0.0.1-go1.99.1.linux-amd64 2
cat >"${t}/due-summary" <<SUMMARY
govulncheck says
fix available: GO-2099-0001 in example.com/vulnlib@v1.0.0, fixed in v1.0.1 (example.com/vfork)
fix available: GO-2099-0005 in example.com/young@v1.0.0, fixed in v1.0.1 (example.com/vfork)
app: fix available: GO-2099-0006 in stdlib@v1.99.0, fixed in v1.99.1 (example.com/app)
no fix yet: GO-2099-0003 in example.com/other@v1.0.0 (example.com/vfork)
SUMMARY
export SEALHOUSE_VULNS="${t}/vulns.lock"
printf '# test\nDAYS=7\n' >"${SEALHOUSE_VULNS}"
"${hack}/vuln-due.sh" "${t}/due-summary" >"${t}/due" 2>"${t}/due.err"
[ "$(cat "${t}/due")" = 'fix available: GO-2099-0001 in example.com/vulnlib@v1.0.0, fixed in v1.0.1 (example.com/vfork)' ] || fail "vuln-due took: $(cat "${t}/due")"
grep -q "^GO-2099-0005: example.com/young v1.0.1 was released $(date -u -d '2 days ago' +%F), ci takes it from $(date -u -d '5 days' +%F)$" "${t}/due.err" ||
  fail "the young fix's wait: $(cat "${t}/due.err")"
grep -q '^GO-2099-0006: stdlib v1.99.1 was released' "${t}/due.err" || fail "a young Go waits from the Go release"
printf 'DAYS=1\n' >"${SEALHOUSE_VULNS}"
[ "$("${hack}/vuln-due.sh" "${t}/due-summary" 2>/dev/null | wc -l)" -eq 3 ] || fail "DAYS=1 did not take the two-day-old fixes"
printf 'DAYS=7\nGO-2099-0005 exploited\nGO-2099-0001 long fixed\n' >"${SEALHOUSE_VULNS}"
"${hack}/vuln-due.sh" "${t}/due-summary" >"${t}/due" 2>"${t}/due.err"
grep -q GO-2099-0005 "${t}/due" || fail "vulns.lock did not take a named fix early"
grep -q '^GO-2099-0001: its fix is over 7 days old, so its line in vulns.lock can go$' "${t}/due.err" || fail "an outdated vulns.lock line not reported"
"${hack}/vuln-due.sh" --rows T app "${t}/due-summary" >"${t}/rows" 2>/dev/null
printf 'T\tapp\t%s\n' $'GO-2099-0001\texample.com/vulnlib\tv1.0.0\tv1.0.1\t2026-01-01' \
  "GO-2099-0005"$'\texample.com/young\tv1.0.0\tv1.0.1\t'"$(date -u -d '2 days ago' +%F)" \
  "GO-2099-0006"$'\tstdlib\tv1.99.0\tv1.99.1\t'"$(date -u -d '5 days' +%F)" $'GO-2099-0003\texample.com/other\tv1.0.0\t\t' |
  cmp - "${t}/rows" || fail "vuln-due rows: $(cat "${t}/rows")"
echo 'govulncheck: no reachable vulnerabilities' >"${t}/clean"
[ "$("${hack}/vuln-due.sh" --rows T sigstore "${t}/clean")" = "$(printf 'T\tsigstore\t\t\t\t\t')" ] || fail "clean row"
: >"${t}/garbled"
expect_fail "${hack}/vuln-due.sh" --rows T sigstore "${t}/garbled"
printf 'DAYS=soon\n' >"${SEALHOUSE_VULNS}"
expect_fail "${hack}/vuln-due.sh" "${t}/due-summary"
printf 'DAYS=7\n' >"${SEALHOUSE_VULNS}"
echo 'fix available: GO-2099-0007 in example.com/unknown@v1.0.0, fixed in v1.0.1 (example.com/vfork)' >"${t}/unknown"
expect_fail "${hack}/vuln-due.sh" "${t}/unknown"
grep -q 'no release time\|example.com/unknown' "${t}/out" || fail "a fix with no release time not reported"
ok "vuln-due holds a fix DAYS from its release, Go's from the Go release, takes what vulns.lock names, and fails on what it cannot date; its trend rows date each fix, give a clean repo one empty row, and refuse an unreadable summary"

grep young "${t}/due-summary" >"${t}/young"
state '{"pulls": []}'
reset_log
"${hack}/vuln-fix.sh" vfork rhtas/main "${t}/young" 2>"${t}/young.err" | grep -q 'no module fixes' || fail "vuln-fix took a fix still baking"
[ -z "$(calls POST /git/commits)" ] || fail "committed a fix still baking"
grep -q 'ci takes it from' "${t}/young.err" || fail "vuln-fix does not say when it takes the fix"
printf 'DAYS=100000\n' >"${SEALHOUSE_VULNS}"
state "$(jq -n --arg f "${file}" '{files: {($f): "TSA_IMAGE=old\n"}, pulls: []}')"
reset_log
"${hack}/bump-pr.sh" timestamp-authority "${bad}" "${registry}/securesign-pqc/tsa@$(crane digest --insecure "${registry}/securesign-pqc/tsa:rhtas-main-${bad:0:12}")" rhtas/main >/dev/null 2>&1 ||
  fail "bump-pr refused a vulnerability whose fix is still baking"
calls POST 'operator/pulls$' | grep -q . || fail "no bump while the fix bakes"
printf 'HI_GO_BUILDER none the Go rule alone\n' >"${w}/go-only"
rm -f "${w}/rows"
WATCH_ROWS="${w}/rows" run_watch "${w}/images" "${w}/go-only" "${t}/go-fix" >/dev/null 2>&1 || fail "watch failed on a Go fix still baking"
[ "$(grep -P '^[^\t]*\tGo\t' "${w}/rows" | cut -f4)" = ok ] || fail "the watch took a Go fix still baking: $(cat "${w}/rows")"
printf 'DAYS=7\n' >"${SEALHOUSE_VULNS}"
ok "vuln-fix, bump-pr and watch all wait out a fix that is still baking"

# watch-pr: one bot PR on ci takes the stale rows, the files ci's notes name with them; the operator's take ci's merged pins.
wp="${t}/watch-pr"
mkdir -p "${wp}/origin"
zero="sha256:$(printf '0%.0s' {1..64})"
old_go="$(pin_image wp/hi/go 1.27-fips-builder "${scan_go}" 2026-11-01T00:00:00Z "GOLANG_VERSION=${scan_go}")"
old_nginx="$(pin_image wp/hi/nginx latest 1.30.8 2026-11-01T00:00:00Z)"
old_opm="$(pin_image wp/opm v1.2.0 v1.2.0 -)"
ms_old="$(pin_image wp/microshift 5.0.0_a 5.0.0 -)"
new_nginx="$(pin_image wp/hi/nginx latest 1.30.9 2026-11-20T00:00:00Z)"
new_opm="$(pin_image wp/opm v1.10.0 v1.10.0 -)"
ms_new="$(pin_image wp/microshift 5.1.0_c 5.1.0 -)"
ci_src="${wp}/ci-src"
mkdir -p "${ci_src}/.github/workflows" "${ci_src}/olm"
printf 'HI_GO_BUILDER=%s\nHI_NGINX=%s\nOPM=%s\nMICROSHIFT_5_0=%s\nMICROSHIFT_4_22=%s\nREGISTRY=r\n' \
  "${old_go}" "${old_nginx}" "${old_opm}" "${ms_old}" "${ms_old}" >"${ci_src}/images.lock"
printf 'GO=%s oldsum\nKIND=k\n' "${scan_go}" >"${ci_src}/tools.lock"
cat >"${ci_src}/watch.lock" <<'LOCK'
# test
HI_GO_BUILDER follow secure-sign-pqc-operator:.github/workflows/sealhouse-resilience.yaml moves with GO
HI_NGINX follow secure-sign-pqc-operator:versions/*/images.env
OPM release ci:olm/kustomization.yaml
MICROSHIFT minor
REGISTRY none local
LOCK
printf "      matrix:\n        version: ['1.33', '1.34']\n      matrix:\n        version: ['4.22', '5.0']\n" >"${ci_src}/.github/workflows/sealhouse-nightly.yaml"
printf '          - --opmImage=%s@%s\n' "${registry}/wp/opm" "${old_opm#*@}" >"${ci_src}/olm/kustomization.yaml"
op_src="${wp}/op-src"
mkdir -p "${op_src}/.github/workflows" "${op_src}/versions/2.0"
printf 'TSA_IMAGE=t\nNGINX_IMAGE=%s@%s\n' "${registry}/wp/hi/nginx" "${zero}" >"${op_src}/versions/2.0/images.env"
printf '      image: %s:1.27-fips-builder@%s\n' "${registry}/wp/hi/go" "${zero}" >"${op_src}/.github/workflows/sealhouse-resilience.yaml"
for src in "${ci_src}" "${op_src}"; do
  git -C "${src}" init -q -b main
  git -C "${src}" add -A
  git -C "${src}" -c user.name=test -c user.email=test@test.invalid commit -q -m init
done
git clone -q --bare "${ci_src}" "${wp}/origin/ci.git"
git clone -q --bare "${op_src}" "${wp}/origin/secure-sign-pqc-operator.git"
jq -n --arg v "go${newer}" '[{version: $v, files: [{os: "linux", arch: "arm64", kind: "archive", sha256: "arm"},
  {os: "linux", arch: "amd64", kind: "source", sha256: "src"}, {os: "linux", arch: "amd64", kind: "archive", sha256: "newsum"}]}]' >"${wp}/dl.json"
# wp_rows ROW... writes watch.sh rows: pin, policy, state, pinned, latest, take, problem.
wp_rows() {
  printf 'date\tpin\tpolicy\tstate\tpinned\tpinned_built\tlatest\tlatest_built\ttake\tproblem\n'
  local r
  for r in "$@"; do
    IFS='|' read -r pin policy state pinned latest take problem <<<"${r}"
    printf 'T\t%s\t%s\t%s\t%s\t\t%s\t\t%s\t%s\n' "${pin}" "${policy}" "${state}" "${pinned}" "${latest}" "${take}" "${problem}"
  done
}
run_wp() { SEALHOUSE_GIT_BASE="${wp}/origin" GO_DOWNLOADS="file://${wp}/dl.json" "${hack}/watch-pr.sh" "$@"; }

floating="$(pin_image wp/hi/go 1.27-fips-builder "${newer}" 2026-11-20T00:00:00Z "GOLANG_VERSION=${newer}")"
wp_rows "HI_GO_BUILDER|follow|stale|${scan_go}|${newer}|${floating}|HI_GO_BUILDER: ${registry}/wp/hi/go:1.27-fips-builder has ${newer}" \
  "HI_NGINX|follow|stale|1.30.8|1.30.9|${new_nginx}|HI_NGINX: the pin is 19 days behind" "OPM|release|stale|v1.2.0|v1.10.0|${new_opm}|OPM: pin OPM=${new_opm}" \
  "MICROSHIFT|minor|stale|5.0|5.1|${ms_new}|MICROSHIFT: tags 5.1" "REGISTRY|none|unwatched|||" "Go|go|stale|${scan_go}|${newer}|Go ${newer}|Go ${newer} fixes vulnerabilities" >"${wp}/rows"
state '{"pulls": [], "checks": []}'
reset_log
run_wp "${wp}/rows" >"${t}/out" 2>&1 || fail "watch-pr failed: $(cat "${t}/out")"
ci_pr="$(calls POST 'ci/pulls$' | jq -s '.[0].body')"
[ "$(jq -r .title <<<"${ci_pr}")" = "Update HI_GO_BUILDER ${newer}, HI_NGINX 1.30.9, OPM v1.10.0, MICROSHIFT_5_1 and Go ${newer}" ] &&
  [ "$(jq -r .base <<<"${ci_pr}")" = main ] && [[ "$(jq -r .head <<<"${ci_pr}")" =~ ^watch/[0-9a-f]{12}$ ]] &&
  jq -r .body <<<"${ci_pr}" | grep -q "the pin is 19 days behind" || fail "the ci watch PR: ${ci_pr}"
ci_tree="$(calls POST 'ci/git/trees$' | jq -c '[.body.tree[].path] | sort')"
[ "${ci_tree}" = '[".github/workflows/sealhouse-nightly.yaml","images.lock","olm/kustomization.yaml","tools.lock"]' ] || fail "the ci PR's files: ${ci_tree}"
ci_files="$(calls POST 'ci/git/blobs$' | jq -r '.body.content')"
grep -qx "HI_GO_BUILDER=${floating}" <<<"${ci_files}" && grep -qx "HI_NGINX=${new_nginx}" <<<"${ci_files}" && grep -qx "OPM=${new_opm}" <<<"${ci_files}" &&
  [ "$(grep -A1 -x "MICROSHIFT_5_1=${ms_new}" <<<"${ci_files}" | tail -1)" = "MICROSHIFT_5_0=${ms_old}" ] || fail "the ci PR's images.lock: ${ci_files}"
grep -qx "        version: \['4.22', '5.0', '5.1'\]" <<<"${ci_files}" && grep -qx "        version: \['1.33', '1.34'\]" <<<"${ci_files}" ||
  fail "the nightly matrix: ${ci_files}"
grep -qx "GO=${newer} newsum" <<<"${ci_files}" && grep -qx "KIND=k" <<<"${ci_files}" || fail "the ci PR's tools.lock: ${ci_files}"
grep -qx "          - --opmImage=${registry}/wp/opm@${new_opm#*@}" <<<"${ci_files}" || fail "the ci PR's OLM opm pin: ${ci_files}"
op_pr="$(calls POST 'secure-sign-pqc-operator/pulls$' | jq -s '.[0].body')"
[ "$(jq -r .title <<<"${op_pr}")" = "Take ci's HI_GO_BUILDER and HI_NGINX pins" ] || fail "the operator watch PR: ${op_pr}"
op_files="$(calls POST 'secure-sign-pqc-operator/git/blobs$' | jq -r '.body.content')"
grep -qx "NGINX_IMAGE=${registry}/wp/hi/nginx@${old_nginx#*@}" <<<"${op_files}" && grep -qx "TSA_IMAGE=t" <<<"${op_files}" &&
  grep -qx "      image: ${old_go}" <<<"${op_files}" || fail "the operator PR does not take ci's merged pins in its own forms: ${op_files}"
[ -z "$(calls POST 'requested_reviewers$')" ] && [ -z "$(calls POST /graphql)" ] && [ -z "$(calls PUT /merge)" ] ||
  fail "watch-pr should ask no one for review and leave the merge to bot-merge"
ok "watch-pr opens one ci PR taking the stale pins, a new minor with its nightly e2e, the builder's Go and ci's other pins, and one operator PR taking ci's merged pins"

ci_name="$(jq -r .head <<<"${ci_pr}")"
state "$(jq -n --arg n "${ci_name}" '{pulls: [{number: 7, base: {ref: "main"}, head: {ref: "watch/000000000000", sha: "d"}},
  {number: 8, base: {ref: "main"}, head: {ref: $n, sha: "e"}}, {number: 9, base: {ref: "main"}, head: {ref: "vulns/x", sha: "f"}}], checks: []}')"
reset_log
run_wp "${wp}/rows" >"${t}/out" 2>&1 || fail "watch-pr failed with its PR open: $(cat "${t}/out")"
grep -q "ci: ${ci_name} is open as PR 8" "${t}/out" && [ -z "$(calls POST 'ci/pulls$')" ] && [ -z "$(calls POST 'ci/git/commits$')" ] &&
  calls PATCH 'ci/pulls/7$' | grep -q . && calls DELETE 'ci/git/refs/heads/watch/000000000000$' | grep -q . && [ -z "$(calls PATCH '/pulls/9$')" ] &&
  calls POST 'ci/issues/7/comments$' | jq -e '.body.body | startswith("Superseded by #8")' >/dev/null ||
  fail "an open watch PR not kept, or the superseded one not closed: $(cat "${t}/out")"
state "$(jq -n --arg n "${ci_name}" '{pulls: [{number: 8, base: {ref: "main"}, head: {ref: $n, sha: "e"}}], checks: [],
  checks_by_sha: {e: [{name: "pr", status: "completed", conclusion: "failure"}, {name: "hand-off", status: "completed", conclusion: "cancelled"}]}}')"
expect_fail run_wp "${wp}/rows"
grep -q "ci: PR 8 (${ci_name}) needs a maintainer: pr$" "${t}/out" || fail "a red watch PR not reported, or its hand-off counted"
state "$(jq -n --arg n "${ci_name}" '{pulls: [{number: 7, base: {ref: "main"}, head: {ref: "watch/000000000000", sha: "d"}},
  {number: 8, base: {ref: "main"}, head: {ref: $n, sha: "e"}}], checks: [], pr_details: {"8": {mergeable: false}}}')"
reset_log
run_wp "${wp}/rows" >"${t}/out" 2>&1 || fail "watch-pr failed on a PR that no longer merges: $(cat "${t}/out")"
grep -q "ci: closed PR 8 (${ci_name}), which no longer merges" "${t}/out" && calls POST 'ci/pulls$' | grep -q . &&
  calls POST 'ci/issues/8/comments$' | jq -se '[.[].body.body] | .[0] | startswith("This no longer merges")' >/dev/null &&
  calls POST 'ci/issues/8/comments$' | jq -se '[.[].body.body] | .[1] == "Opened again on main as #102."' >/dev/null &&
  calls POST 'ci/issues/7/comments$' | jq -e '.body.body | startswith("Superseded by #102")' >/dev/null ||
  fail "a PR that no longer merges not opened again, or its comments: $(calls POST '/comments$')"
ok "watch-pr keeps its open PR, closes the one it supersedes and one that no longer merges, and fails on a red one"

wp_rows "HI_NGINX|follow|ok|1.30.8|1.30.8||" "Go|go|stale|${scan_go}|${newer}|Go ${newer}|Go ${newer} fixes vulnerabilities" >"${wp}/rows"
git -C "${op_src}" remote add origin "${wp}/origin/secure-sign-pqc-operator.git"
printf 'TSA_IMAGE=t\nNGINX_IMAGE=%s@%s\n' "${registry}/wp/hi/nginx" "${old_nginx#*@}" >"${op_src}/versions/2.0/images.env"
printf '      image: %s\n' "${old_go}" >"${op_src}/.github/workflows/sealhouse-resilience.yaml"
git -C "${op_src}" -c user.name=test -c user.email=test@test.invalid commit -qam synced
git -C "${op_src}" push -q origin main
state '{"pulls": [{"number": 7, "base": {"ref": "main"}, "head": {"ref": "watch/000000000000", "sha": "d"}}], "checks": []}'
reset_log
run_wp "${wp}/rows" >"${t}/out" 2>&1 || fail "watch-pr failed waiting for the builder: $(cat "${t}/out")"
grep -q "waiting for its tag to build with Go ${newer}" "${t}/out" && grep -q "^ci: nothing to take" "${t}/out" &&
  grep -q "^secure-sign-pqc-operator: nothing to take" "${t}/out" && [ -z "$(calls POST '/pulls$')" ] && calls PATCH 'ci/pulls/7$' | grep -q . &&
  calls POST 'ci/issues/7/comments$' | jq -e '.body.body | startswith("Nothing is left to take")' >/dev/null ||
  fail "a Go fix the builder lacks, or nothing to take: $(cat "${t}/out")"
printf 'TSA_IMAGE=t\n' >"${op_src}/versions/2.0/images.env"
git -C "${op_src}" -c user.name=test -c user.email=test@test.invalid commit -qam dropped
git -C "${op_src}" push -q origin main
state '{"pulls": [], "checks": []}'
expect_fail run_wp "${wp}/rows"
grep -q "versions/2.0/images.env, which watch.lock names for HI_NGINX, does not pin its image" "${t}/out" || fail "a note's file without the pin not reported"
ok "watch-pr waits for a builder with the Go fix, closes its PRs when nothing is stale, and fails on a note's file without the pin"

# timer: at 10:10, wf-a ran for 08:45; wf-b ran for 09:00 and by hand at 10:06, neither of which is its 10:00;
# wf-c's 23:45 was missed yesterday; the operator's 09:45 was cancelled.
export SEALHOUSE_SCHEDULE="${t}/schedule.lock"
printf '# test\nci wf-a.yaml 08:45\nci wf-b.yaml *:00 x=1\nci wf-c.yaml 11:00,23:45\nsecure-sign-pqc-operator res.yaml 09:45 long=true\n' >"${SEALHOUSE_SCHEDULE}"
trun() { jq -nc --arg w "$1" --arg t "$2" --arg e "$3" --arg c "$4" '{path: (".github/workflows/" + $w), display_title: $t, event: $e, created_at: $c}'; }
state "$(jq -n --argjson ci "[$(trun wf-a.yaml 'timer 2026-11-23T08:45Z' workflow_dispatch 2026-11-23T08:46:00Z),
  $(trun wf-b.yaml 'timer 2026-11-23T09:00Z' workflow_dispatch 2026-11-23T09:01:00Z), $(trun wf-b.yaml sealhouse-wf-b workflow_dispatch 2026-11-23T10:06:00Z),
  $(trun wf-c.yaml 'timer 2026-11-22T23:45Z' schedule 2026-11-22T23:46:00Z)]" \
  --argjson op "[$(trun res.yaml 'timer 2026-11-23T09:45Z' workflow_dispatch 2026-11-23T09:46:00Z | jq -c '.conclusion = "cancelled"')]" \
  '{runs_by_repo: {ci: $ci, "secure-sign-pqc-operator": $op}, fail_paths: []}')"
reset_log
GH_TOKEN=ci-token TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer.sh" >"${t}/timer.out"
[ "$(cat "${t}/timer.out")" = "ci wf-a.yaml: ran for 2026-11-23T08:45Z
ci wf-b.yaml: started for 2026-11-23T10:00Z
ci wf-c.yaml: started for 2026-11-22T23:45Z
secure-sign-pqc-operator res.yaml: started for 2026-11-23T09:45Z" ] || fail "timer: $(cat "${t}/timer.out")"
[ "$(calls POST /dispatches | jq -cS '[.path, .auth, .body]' | sort)" = "$(printf '%s\n' \
  '["/repos/securesign-pqc/ci/actions/workflows/wf-b.yaml/dispatches","Bearer ci-token",{"inputs":{"timer":"timer 2026-11-23T10:00Z","x":"1"},"ref":"main"}]' \
  '["/repos/securesign-pqc/ci/actions/workflows/wf-c.yaml/dispatches","Bearer ci-token",{"inputs":{"timer":"timer 2026-11-22T23:45Z"},"ref":"main"}]' \
  '["/repos/securesign-pqc/secure-sign-pqc-operator/actions/workflows/res.yaml/dispatches","Bearer installation-token",{"inputs":{"long":"true","timer":"timer 2026-11-23T09:45Z"},"ref":"main"}]')" ] ||
  fail "timer dispatches: $(calls POST /dispatches | jq -cS '[.path, .auth, .body]')"
calls GET 'wf-a.yaml/runs' | jq -e '.path | test("event=workflow_dispatch&created=%3E%3D2026-11-23T08:45:00Z")' >/dev/null || fail "timer lists runs since the time"
calls POST access_tokens | jq -e '.body == {permissions: {actions: "write"}, repositories: ["secure-sign-pqc-operator"]}' >/dev/null || fail "timer token scope"
ok "timer starts each workflow whose latest time has no run it started, or only a cancelled one, yesterday's too, with ci's token for ci and the dispatch App's elsewhere"

printf 'ci wf-a.yaml 8:45\nci wf-e.yaml 08:40\nci wf-d.yaml 00:00\n' >"${SEALHOUSE_SCHEDULE}"
state '{"fail_paths": ["wf-d.yaml/dispatches"]}'
reset_log
GH_TOKEN=ci-token TIMER_NOW=2026-11-23T10:10:00Z expect_fail "${hack}/timer.sh"
grep -q 'bad time 8:45' "${t}/out" && grep -q 'bad time 08:40' "${t}/out" && grep -q 'wf-d.yaml: cannot start it' "${t}/out" || fail "timer failures: $(cat "${t}/out")"
calls POST /dispatches | jq -se 'length > 0 and all(.path | test("wf-d.yaml"))' >/dev/null || fail "a bad row stopped the next one"
state '{"fail_paths": []}'
state '{"fail_once_paths": ["wf-once.yaml/dispatches"]}'
reset_log
GH_TOKEN=ci-token bash -c 'source "$1/github.sh"; gh_api POST /repos/securesign-pqc/ci/actions/workflows/wf-once.yaml/dispatches "{\"ref\": \"main\"}"' _ "${hack}" >/dev/null ||
  fail "a one-off 502 was not retried"
[ "$(calls POST wf-once.yaml/dispatches | wc -l)" -eq 2 ] || fail "dispatch calls: $(calls POST wf-once.yaml/dispatches)"
ok "a one-off server error is retried"

gh() { GH_TOKEN=ci-token bash -c 'source "$1/github.sh"; shift; "$@"' _ "${hack}" "$@"; }
state '{"fail_paths": ["/git/refs$"]}'
reset_log
gh gh_branch securesign-pqc/ci bump/x "$(printf 'd%.0s' {1..40})" || fail "gh_branch did not move a branch left behind"
calls PATCH 'git/refs/heads/bump/x$' | jq -e '.body.force == true' >/dev/null || fail "gh_branch PATCH: $(calls PATCH git/refs)"
state '{"fail_paths": ["/git/refs$", "/git/refs/heads/bump/x$"]}'
! gh gh_branch securesign-pqc/ci bump/x "$(printf 'd%.0s' {1..40})" 2>/dev/null || fail "gh_branch passed when it could neither create nor move"
ok "gh_branch moves a branch an earlier run left, and fails when it can do neither"

state '{"fail_paths": ["/pulls$"], "pulls": [{"number": 7, "base": {"ref": "main"}, "head": {"ref": "bump/x"}}]}'
[ "$(jq -n '{title: "t", head: "bump/x", base: "main"}' | gh gh_pr securesign-pqc/ci | jq .number)" = 7 ] || fail "gh_pr did not return the open PR"
! jq -n '{title: "t", head: "bump/y", base: "main"}' | gh gh_pr securesign-pqc/ci >/dev/null 2>&1 || fail "gh_pr passed with no PR"
state '{"fail_paths": [], "pulls": []}'
[ "$(jq -n '{title: "t", head: "bump/z", base: "main"}' | gh gh_pr securesign-pqc/ci | jq .number)" = 100 ] || fail "gh_pr did not open a PR"
ok "gh_pr opens a PR, or returns the one an earlier run left open, and fails when there is neither"
unset SEALHOUSE_SCHEDULE
reset_log
GH_TOKEN=ci-token TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer.sh" >/dev/null || fail "timer refused schedule.lock"
[ "$(calls POST /dispatches | wc -l)" -eq "$(grep -c '^[a-z]' "${root}/schedule.lock")" ] || fail "schedule.lock: not every row started"
ok "timer fails on a bad time, or one off the quarter hour, or a refused start but carries on with the other rows; schedule.lock parses"

# timer-next: at 10:10 run 5, a link asked for at 09:55, starts the next link unless another is waiting or queued;
# a run in progress or done, or one started by hand, does not count.
lrun() { jq -nc --argjson id "$1" --arg t "$2" --arg s "$3" --arg c "$4" '{id: $id, path: ".github/workflows/sealhouse-timer.yaml", display_title: $t, status: $s, event: "workflow_dispatch", created_at: $c}'; }
state "$(jq -n --argjson ci "[$(lrun 5 'timer link' in_progress 2026-11-23T09:55:00Z), $(lrun 4 'timer link' completed 2026-11-23T09:40:00Z),
  $(lrun 6 'timer link' in_progress 2026-11-23T10:09:00Z), $(lrun 7 sealhouse-timer pending 2026-11-23T10:09:30Z)]" '{runs_by_repo: {ci: $ci}, fail_paths: []}')"
reset_log
GH_TOKEN=ci-token GITHUB_RUN_ID=5 TIMER_CHAINED=true TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" >"${t}/next.out"
grep -qx 'timer: next link started' "${t}/next.out" || fail "timer-next: $(cat "${t}/next.out")"
[ "$(calls POST /dispatches | jq -cS '[.path, .auth, .body]')" = \
  '["/repos/securesign-pqc/ci/actions/workflows/sealhouse-timer.yaml/dispatches","Bearer ci-token",{"inputs":{"chained":"true"},"ref":"main"}]' ] ||
  fail "timer-next dispatch: $(calls POST /dispatches)"
calls GET 'sealhouse-timer.yaml/runs' | jq -e '.path | test("created=%3E%3D2026-11-22T10:10:00Z")' >/dev/null || fail "timer-next lists the last day's runs"
for s in queued waiting; do
  state "$(jq -n --argjson ci "[$(lrun 5 'timer link' in_progress 2026-11-23T09:55:00Z), $(lrun 8 'timer link' "${s}" 2026-11-23T10:09:00Z)]" '{runs_by_repo: {ci: $ci}}')"
  reset_log
  GH_TOKEN=ci-token GITHUB_RUN_ID=5 TIMER_CHAINED=true TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" >"${t}/next.out"
  grep -qx 'timer: link 8 is waiting' "${t}/next.out" && [ -z "$(calls POST /dispatches)" ] || fail "timer-next started a second link beside a ${s} one"
done
reset_log
GH_TOKEN=ci-token GITHUB_RUN_ID=7 TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" >/dev/null
[ -z "$(calls POST /dispatches)" ] || fail "a run started by hand started a second link beside a waiting one"
ok "timer-next starts the next link unless another is waiting or queued, whichever run asks"

state "$(jq -n --argjson ci "[$(lrun 5 'timer link' in_progress 2026-11-23T10:05:00Z)]" '{runs_by_repo: {ci: $ci}}')"
reset_log
GH_TOKEN=ci-token GITHUB_RUN_ID=5 TIMER_CHAINED=true TIMER_NOW=2026-11-23T10:10:00Z expect_fail "${hack}/timer-next.sh"
grep -q 'needs its wait' "${t}/out" && [ -z "$(calls POST /dispatches)" ] || fail "timer-next chained without the environment's wait: $(cat "${t}/out")"
GH_TOKEN=ci-token GITHUB_RUN_ID=9 TIMER_CHAINED=true TIMER_NOW=2026-11-23T10:10:00Z expect_fail "${hack}/timer-next.sh"
grep -q 'cannot find run 9' "${t}/out" || fail "timer-next without its own run: $(cat "${t}/out")"
GH_TOKEN=ci-token GITHUB_RUN_ID=9 TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" >/dev/null || fail "timer-next refused a run started by hand"
state "$(jq -n --argjson ci "[$(lrun 5 'timer link' in_progress 2026-11-23T09:55:00Z)]" '{runs_by_repo: {ci: $ci}, unlisted_runs: [5]}')"
reset_log
GH_TOKEN=ci-token GITHUB_RUN_ID=5 TIMER_CHAINED=true TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" >"${t}/next.out" ||
  fail "timer-next needs its run in the day's list"
ok "timer-next stops the chain when a link did not wait, and needs its own run only for a link, asked for by id"

state "$(jq -n --argjson ci "[$(lrun 5 'timer link' completed 2026-11-23T09:55:00Z)]" '{runs_by_repo: {ci: $ci}}')"
reset_log
TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" --start >"${t}/next.out"
grep -qx 'timer: started' "${t}/next.out" || fail "timer-next --start: $(cat "${t}/next.out")"
[ "$(calls POST /dispatches | jq -cS '[.auth, .body]')" = '["Bearer installation-token",{"inputs":{},"ref":"main"}]' ] ||
  fail "timer-next --start dispatch: $(calls POST /dispatches)"
calls POST access_tokens | jq -e '.body == {permissions: {actions: "write"}, repositories: ["ci"]}' >/dev/null || fail "timer-next --start token scope"
state "$(jq -n --argjson ci "[$(lrun 6 'timer link' waiting 2026-11-23T10:00:00Z)]" '{runs_by_repo: {ci: $ci}}')"
reset_log
TIMER_NOW=2026-11-23T10:10:00Z "${hack}/timer-next.sh" --start >/dev/null
[ -z "$(calls POST /dispatches)" ] || fail "timer-next --start started the timer beside a waiting link"
expect_fail "${hack}/timer-next.sh" now
ok "timer-next --start starts the timer with the dispatch App only when no link is waiting"

echo "test-github: all passed"
