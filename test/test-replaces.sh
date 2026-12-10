#!/usr/bin/env bash
# test-replaces.sh
set -euo pipefail
unset GITHUB_REPOSITORY_OWNER SEALHOUSE_ORG

ci_root="$(cd "$(dirname "$0")/.." && pwd)"
t="$(mktemp -d)"
trap 'chmod -R u+w "${t}"; rm -rf "${t}"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
# semver's dependency, which the scratch proxy does not serve.
GOMODCACHE="${t}/modcache" go -C "${ci_root}/tools/semver" mod download
export GOPROXY="file://${t}/proxy" GONOPROXY=none GOSUMDB=off GOFLAGS= GOWORK=off
export GOMODCACHE="${t}/modcache" GOTOOLCHAIN=local
gover="$(go env GOVERSION | sed -E 's/^go([0-9]+\.[0-9]+).*/\1/')"

fail() { echo "FAIL: $*" >&2; exit 1; }

# publish SERVED VERSION MODULE [REQUIRE...] puts a module version in the
# proxy at path SERVED. A REQUIRE starting with ~ is required but not imported.
publish() {
  local served="$1" ver="$2" mod="$3" dir="${t}/proxy/$1/@v" src="${t}/src/$1@$2" pkg="${3##*/}" r
  shift 3
  mkdir -p "${dir}" "${src}"
  {
    printf 'module %s\n\ngo %s\n' "${mod}" "${gover}"
    for r in "$@"; do printf '\nrequire %s\n' "${r#\~}"; done
  } >"${src}/go.mod"
  {
    printf 'package %s\n\n' "${pkg}"
    for r in "$@"; do [[ "${r}" == \~* ]] || printf 'import _ "%s"\n' "${r% *}"; done
    printf '\nconst Version = "%s"\n' "${ver}"
  } >"${src}/${pkg}.go"
  cp "${src}/go.mod" "${dir}/${ver}.mod"
  printf '{"Version":"%s","Time":"2026-01-01T00:00:00Z"}\n' "${ver}" >"${dir}/${ver}.info"
  (cd "${t}/src" && zip -qr "${dir}/${ver}.zip" "${served}@${ver}")
  echo "${ver}" >>"${dir}/list"
}
# Upstream: lib, used directly and through mid; extra, used by nothing yet.
publish example.com/lib v1.0.0 example.com/lib
publish example.com/mid v1.0.0 example.com/mid "example.com/lib v1.0.0"
publish example.com/extra v1.0.0 example.com/extra
# Fork releases: lib rhtas.1 and rhtas.2; mid rhtas.1, which uses extra.
publish github.com/securesign-pqc/lib v1.0.1-rhtas.1 example.com/lib
publish github.com/securesign-pqc/lib v1.0.1-rhtas.2 example.com/lib
publish github.com/securesign-pqc/mid v1.0.1-rhtas.1 example.com/mid "example.com/lib v1.0.0" "example.com/extra v1.0.0"
publish github.com/securesign-pqc/extra v1.0.1-rhtas.1 example.com/extra

# The consumer: a module using lib and mid, with a submodule replacing the
# root by directory.
app="${t}/app"
mkdir -p "${app}/sub"
git -C "${app}" init -q -b main
printf 'module example.com/app\n\ngo %s\n' "${gover}" >"${app}/go.mod"
printf 'package app\n\nimport (\n\t_ "example.com/lib"\n\t_ "example.com/mid"\n)\n' >"${app}/app.go"
go -C "${app}" get example.com/lib@v1.0.0 example.com/mid@v1.0.0 2>/dev/null
printf 'module example.com/app/sub\n\ngo %s\n\nrequire example.com/app v0.0.0\n\nreplace example.com/app => ../\n' "${gover}" >"${app}/sub/go.mod"
printf 'package sub\n\nimport _ "example.com/app"\n' >"${app}/sub/sub.go"
go -C "${app}/sub" mod tidy 2>/dev/null
git -C "${app}" add -A
git -C "${app}" commit -q -m app

inv="${t}/replaces.lock"
apply() { "${ci_root}/hack/apply-replaces.sh" "${app}" "${inv}" 2>/dev/null; }
check() { "${ci_root}/hack/check-replaces.sh" "${app}" "${inv}" 2>"${t}/check.err" >/dev/null; }
replace_of() { go mod edit -json "${app}/${2:-.}/go.mod" | jq -r --arg m "$1" '.Replace // [] | .[] | select(.Old.Path == $m) | .New.Path + "@" + (.New.Version // "")'; }
committed() { git -C "${app}" add -A && git -C "${app}" commit -q -m "$1"; }

# 0. replaces.lock lines: the reason is last and may run to several words, but there must be one.
inventory() { bash -c 'source "$1/hack/lib.sh" && replaces_inventory "$2"' _ "${ci_root}" "${inv}"; }
echo "example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.1 upstream>=v1.0.1 GO-2026-0001 in lib's parser" >"${inv}"
[ "$(inventory)" = "$(cat "${inv}")" ] || fail "a reason of several words was refused"
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.1 upstream-pr=507 lib#507' >"${inv}"
[ "$(inventory)" = "$(cat "${inv}")" ] || fail "upstream-pr=N was refused"
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.1 promote=v1.1.0 lib#507' >"${inv}"
[ "$(inventory)" = "$(cat "${inv}")" ] || fail "promote=vX.Y.Z was refused"
echo "example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.1 carry=56 the fork's own change" >"${inv}"
[ "$(inventory)" = "$(cat "${inv}")" ] || fail "carry=N was refused"
for bad in 'upstream>=v1.0.1' 'upstream-pr=507' 'carry=56' 'carry=x fork change' 'carry= fork change' 'upstream-pr=x lib#507' 'upstream<=v1.0.1 GO-2026-0001' 'promote=v1.1 lib#507' 'promote=1.1.0 lib#507'; do
  echo "example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.1 ${bad}" >"${inv}"
  if inventory 2>/dev/null; then fail "accepted ${bad}"; fi
done
echo "ok: a replaces.lock reason is the rest of the line, the drop is upstream>=vX.Y.Z, upstream-pr=N, carry=N or promote=vX.Y.Z, and other lines are refused"

# 1. lib's fork release: replaced in both modules, check passes, a second
# apply changes nothing.
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.1 upstream>=v1.0.1 GO-2026-0001' >"${inv}"
check && fail "check passed before the replace was applied"
apply
check || fail "check failed after apply: $(cat "${t}/check.err")"
[ "$(replace_of example.com/lib)" = github.com/securesign-pqc/lib@v1.0.1-rhtas.1 ] || fail "app: lib replaced by '$(replace_of example.com/lib)'"
[ "$(replace_of example.com/lib sub)" = github.com/securesign-pqc/lib@v1.0.1-rhtas.1 ] || fail "sub: lib replaced by '$(replace_of example.com/lib sub)'"
go -C "${app}" build ./... || fail "app does not build with the replace"
committed "replace lib"
apply
[ -z "$(git -C "${app}" status --porcelain)" ] || fail "a second apply changed: $(git -C "${app}" status --porcelain | tr '\n' ' ')"
echo "ok: apply-replaces.sh applies the inventory, and a second run changes nothing"

# 2. The inventory moves on to rhtas.2.
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 upstream>=v1.0.1 GO-2026-0001' >"${inv}"
check && fail "check passed with the replace one release behind"
grep -q 'replaces.lock has example.com/lib => github.com/securesign-pqc/lib v1.0.1-rhtas.2' "${t}/check.err" || fail "unexpected check error: $(cat "${t}/check.err")"
apply
check || fail "check failed after apply: $(cat "${t}/check.err")"
[ "$(replace_of example.com/lib)" = github.com/securesign-pqc/lib@v1.0.1-rhtas.2 ] || fail "lib replaced by '$(replace_of example.com/lib)'"
committed "lib rhtas.2"
echo "ok: an inventory moved to a newer release fails the check until applied"

# 2b. Upstream moves the consumer to a lib newer than the fork release: the replace would downgrade it.
publish example.com/lib v1.1.0 example.com/lib
go mod edit -require=example.com/lib@v1.1.0 "${app}/go.mod"
go -C "${app}" mod tidy 2>/dev/null
"${ci_root}/hack/apply-replaces.sh" "${app}" "${inv}" 2>"${t}/apply.err" >/dev/null &&
  fail "apply replaced lib v1.1.0 with the older v1.0.1-rhtas.2"
grep -q "^go.mod: example.com/lib v1.1.0 is newer than replaces.lock's github.com/securesign-pqc/lib v1.0.1-rhtas.2" "${t}/apply.err" ||
  fail "unexpected apply error: $(cat "${t}/apply.err")"
check && fail "check passed with lib replaced below the version the build selects"
grep -q "^\./go.mod: example.com/lib v1.1.0 is newer than" "${t}/check.err" || fail "unexpected check error: $(cat "${t}/check.err")"
publish github.com/securesign-pqc/lib v1.1.1-rhtas.1 example.com/lib
echo 'example.com/lib github.com/securesign-pqc/lib v1.1.1-rhtas.1 upstream>=v1.1.1 GO-2026-0001' >"${inv}"
"${ci_root}/hack/apply-replaces.sh" "${app}" "${inv}" || fail "apply failed with a fork release newer than the build needs"
check || fail "check failed after apply: $(cat "${t}/check.err")"
git -C "${app}" checkout -q -- .
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 upstream>=v1.0.1 GO-2026-0001' >"${inv}"
echo "ok: a fork release older than the version the build selects fails apply and check until the fork catches up"

# 3. mid's fork release brings in extra, which the inventory also holds.
{
  echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 upstream>=v1.0.1 GO-2026-0001'
  echo 'example.com/mid github.com/securesign-pqc/mid v1.0.1-rhtas.1 upstream>=v1.0.1 GO-2026-0002'
  echo 'example.com/extra github.com/securesign-pqc/extra v1.0.1-rhtas.1 upstream>=v1.0.1 GO-2026-0003'
} >"${inv}"
apply
check || fail "check failed after apply: $(cat "${t}/check.err")"
[ "$(replace_of example.com/extra)" = github.com/securesign-pqc/extra@v1.0.1-rhtas.1 ] || fail "extra replaced by '$(replace_of example.com/extra)'"
go -C "${app}" build ./... || fail "app does not build with the replaces"
committed "mid and extra"
echo "ok: an inventory module a fork release brings in is replaced too"

# 4. sub's directory replace of the root survives every apply, even with the
# inventory holding example.com/app itself, which the root must not replace.
echo 'example.com/app github.com/securesign-pqc/app v1.0.1-rhtas.1 upstream>=v1.0.1 GO-2026-0004' >>"${inv}"
apply
check || fail "check failed with the consumer's own module in the inventory: $(cat "${t}/check.err")"
[ -z "$(replace_of example.com/app)" ] || fail "app replaces itself with $(replace_of example.com/app)"
[ "$(replace_of example.com/app sub)" = "../@" ] || fail "sub's directory replace is now '$(replace_of example.com/app sub)'"
[ -z "$(git -C "${app}" status --porcelain)" ] || fail "the consumer's own module changed: $(git -C "${app}" status --porcelain | tr '\n' ' ')"
echo "ok: a replace to a directory inside the repo is left alone, and a module never replaces itself"

# 5. The inventory drops lib, then everything.
grep -v '^example.com/lib ' "${inv}" >"${inv}.new" && mv "${inv}.new" "${inv}"
check && fail "check passed with a replace the inventory no longer holds"
apply
check || fail "check failed after apply: $(cat "${t}/check.err")"
[ -z "$(replace_of example.com/lib)" ] || fail "lib still replaced by $(replace_of example.com/lib)"
: >"${inv}"
apply
check || fail "check failed after apply: $(cat "${t}/check.err")"
go mod edit -json "${app}/go.mod" | jq -e '[.Replace // [] | .[] | select(.New.Path | startswith("github.com/securesign-pqc/"))] | length == 0' >/dev/null ||
  fail "fork replaces left with an empty inventory"
go -C "${app}" build ./... || fail "app does not build with the replaces removed"
echo "ok: an inventory line removed takes its replace with it"

# 6. A maintainer promotes lib to upstream v1.1.0.
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 upstream>=v1.0.1 GO-2026-0001' >"${inv}"
apply
committed "lib rhtas.2 again"
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 promote=v1.1.0 GO-2026-0001' >"${inv}"
check || fail "check refused a consumer still on the replace: $(cat "${t}/check.err")"
apply
[ -z "$(git -C "${app}" status --porcelain)" ] || fail "apply moved a consumer below v1.1.0: $(git -C "${app}" status --porcelain | tr '\n' ' ')"
# The sync's Go-Get bump on top of the replaces carry: the replace now holds the module below its require.
for m in sub .; do
  go mod edit -require=example.com/lib@v1.1.0 "${app}/${m}/go.mod"
  go -C "${app}/${m}" mod tidy 2>/dev/null
done
check && fail "check passed a replace that downgrades lib"
apply
[ -z "$(replace_of example.com/lib)$(replace_of example.com/lib sub)" ] || fail "apply kept the replace of a lib past promote=v1.1.0"
check || fail "check refused a consumer that took upstream v1.1.0: $(cat "${t}/check.err")"
go -C "${app}" build ./... || fail "app does not build on upstream lib v1.1.0"
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 promote=v1.2.0 GO-2026-0001' >"${inv}"
check && fail "check passed lib v1.1.0 without a replace for promote=v1.2.0"
grep -q 'uses example.com/lib but does not replace it' "${t}/check.err" || fail "unexpected check error: $(cat "${t}/check.err")"
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 upstream>=v1.0.1 GO-2026-0001' >"${inv}"
check && fail "check passed lib without a replace for a line not promoted"
echo "ok: promote=vX.Y.Z keeps a consumer's replace below the release, and drops it once the consumer requires the release"

# 7. lone has lib only in its module graph: wide requires lib but imports none of it.
publish example.com/wide v1.0.0 example.com/wide "~example.com/lib v1.0.0"
lone="${t}/lone"
mkdir -p "${lone}"
git -C "${lone}" init -q -b main
printf 'module example.com/lone\n\ngo %s\n' "${gover}" >"${lone}/go.mod"
printf 'package lone\n\nimport _ "example.com/wide"\n' >"${lone}/lone.go"
go -C "${lone}" get example.com/wide@v1.0.0 2>/dev/null
go -C "${lone}" mod tidy 2>/dev/null
go -C "${lone}" list -m all | grep -qx 'example.com/lib v1.0.0' || fail "lone's module graph does not hold lib v1.0.0"
git -C "${lone}" add -A
git -C "${lone}" commit -q -m lone
lone_apply() { "${ci_root}/hack/apply-replaces.sh" "${lone}" "${inv}" 2>/dev/null; }
lone_check() { "${ci_root}/hack/check-replaces.sh" "${lone}" "${inv}" 2>"${t}/check.err" >/dev/null; }
lone_replace() { go mod edit -json "${lone}/go.mod" | jq -r '.Replace // [] | .[] | select(.Old.Path == "example.com/lib") | .New.Path + "@" + .New.Version'; }
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 upstream>=v1.0.1 GO-2026-0001' >"${inv}"
lone_apply
[ "$(lone_replace)" = github.com/securesign-pqc/lib@v1.0.1-rhtas.2 ] || fail "lone: a line not promoted left lib unreplaced in the graph"
git -C "${lone}" commit -q -am "replace lib"
echo 'example.com/lib github.com/securesign-pqc/lib v1.0.1-rhtas.2 promote=v1.1.0 GO-2026-0001' >"${inv}"
lone_apply
[ -z "$(lone_replace)" ] || fail "apply kept the replace of a lib lone never uses"
lone_check || fail "check refused lone without the replace of a lib it never uses: $(cat "${t}/check.err")"
git -C "${lone}" add -A
git -C "${lone}" commit -q -m "drop lib"
lone_apply
[ -z "$(git -C "${lone}" status --porcelain)" ] || fail "apply put back the replace of a lib lone never uses: $(git -C "${lone}" diff)"
# lone starts to use lib, still at v1.0.0: the promotion holds again.
printf 'package lone\n\nimport (\n\t_ "example.com/lib"\n\t_ "example.com/wide"\n)\n' >"${lone}/lone.go"
go -C "${lone}" mod tidy 2>/dev/null
lone_check && fail "check passed lone using lib v1.0.0 without a replace for promote=v1.1.0"
grep -q 'uses example.com/lib but does not replace it' "${t}/check.err" || fail "unexpected check error: $(cat "${t}/check.err")"
lone_apply
[ "$(lone_replace)" = github.com/securesign-pqc/lib@v1.0.1-rhtas.2 ] || fail "apply did not replace a lib lone now uses below v1.1.0"
echo "ok: promote=vX.Y.Z needs no replace where the module is only in the graph, and wants one again once a package uses it"
