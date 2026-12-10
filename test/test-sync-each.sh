#!/usr/bin/env bash
# test-sync-each.sh: sync-each.sh runs every fork and names each failure with its error.
set -euo pipefail
unset GITHUB_REPOSITORY_OWNER SEALHOUSE_ORG

ci_root="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

mkdir -p "${tmp}/hack"
cp "${ci_root}/hack/sync-each.sh" "${tmp}/hack/"
cat >"${tmp}/forks.lock" <<'EOF'
# <fork> <upstream url> <upstream branch>
alpha https://example.invalid/alpha.git main
beta https://example.invalid/beta.git main
gamma https://example.invalid/gamma.git master
delta https://example.invalid/delta.git main
EOF
cat >"${tmp}/hack/sync-fork.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  beta)
    echo "remote: Create a pull request for 'rhtas/sync'" >&2
    echo "conflict replaying 4a094c4 UPSTREAM: 1036: subject:" >&2
    echo "pkg/a_test.go" >&2
    echo "fix the carry on rhtas/main against main 6115848 and sync again" >&2
    exit 1 ;;
  delta) exit 3 ;;
  *) echo "remote: pushed" >&2; echo "$1: rhtas/sync is abc" ;;
esac
EOF
cat >"${tmp}/hack/sync-finish.sh" <<'EOF'
#!/usr/bin/env bash
echo "$1: rhtas/main is abc"
EOF
chmod +x "${tmp}/hack/"*.sh

out="${tmp}/out" summary="${tmp}/summary"
if GITHUB_STEP_SUMMARY="${summary}" "${tmp}/hack/sync-each.sh" start >"${out}" 2>&1; then
  fail "start succeeded with two failing forks"
fi
for f in alpha beta gamma delta; do
  grep -qx "::group::${f}" "${out}" || fail "${f} was not run"
done
grep -qx 'start: 2 fork(s) failed: beta delta' "${out}" || fail "no failure line: $(cat "${out}")"
grep -qx '::error title=start failed for beta::conflict replaying 4a094c4 UPSTREAM: 1036: subject:%0Apkg/a_test.go%0Afix the carry on rhtas/main against main 6115848 and sync again' "${out}" ||
  fail "beta's annotation is wrong: $(grep '::error' "${out}")"
grep -qx '::error title=start failed for delta::exited non-zero without an error message' "${out}" || fail "delta's annotation is wrong"
grep -q 'remote:' "${summary}" && fail "push progress reached the summary"
grep -qx '### start failed for beta' "${summary}" || fail "no step summary for beta"
grep -qx 'pkg/a_test.go' "${summary}" || fail "beta's files missing from the step summary"

"${tmp}/hack/sync-each.sh" finish >"${out}" 2>&1 || fail "finish failed: $(cat "${out}")"
[ "$(grep -c ': rhtas/main is abc$' "${out}")" -eq 4 ] || fail "finish did not run every fork"
grep -qx 'finish: every fork succeeded' "${out}" || fail "no success line"
echo "ok: sync-each runs every fork and reports the failures"
