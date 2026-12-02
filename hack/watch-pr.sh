#!/usr/bin/env bash
# watch-pr.sh ROWS opens a bot PR on ci's main taking the stale pins in watch.sh's ROWS: a follow or release pin moves
# to the image the watch offers, a minor family gains a pin and a nightly e2e for its newer minor, and GO in tools.lock
# moves to the Go HI_GO_BUILDER builds with. ci's files watch.lock names for a pin move with it; the operator's take
# ci's merged pins in a PR of their own. A watch PR that a newer one supersedes, or that has nothing left to take, is
# closed. bot-merge.sh merges it once its checks pass, if it moves only what watch.lock lets the watch move.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "${root}/hack/github.sh"

[ $# -eq 1 ] || { echo "usage: $0 ROWS" >&2; exit 2; }
rows="$1"
base_url="${SEALHOUSE_GIT_BASE:-https://github.com/${gh_org}}"
downloads="${GO_DOWNLOADS:-https://go.dev/dl/?mode=json&include=all}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
failed=0

ci="${work}/ci"
git clone -q --filter=blob:none -b main "${base_url}/ci.git" "${ci}"
cp "${ci}/images.lock" "${work}/merged.lock"

entries() { grep -vE '^(#|[[:space:]]*$)' "${ci}/watch.lock"; }

# targets NOTE prints the <repo>:<path> words a note starts with, as watch.sh reads them.
targets() {
  local w
  for w in $1; do
    [[ "${w}" =~ ^[a-z0-9-]+:[^[:space:]]+$ ]] || break
    echo "${w}"
  done
}

ere() { sed 's/[][\.*^$+?(){}|]/\\&/g' <<<"$1"; }

join() {
  local out="" i
  for ((i = 1; i <= $#; i++)); do
    if [ "${i}" -eq 1 ]; then out="${!i}"; elif [ "${i}" -eq $# ]; then out+=" and ${!i}"; else out+=", ${!i}"; fi
  done
  echo "${out}"
}

# retarget FILE REF TAGS moves FILE's pins of REF's repository, untagged or at a tag matching TAGS, to REF.
# It fails when FILE has none.
retarget() {
  local file="$1" ref="$2" tags="$3" name="${2%@*}" repo tag r
  repo="${name%:*}" tag="${name##*:}" r="$(ere "${name%:*}")"
  grep -qE "${r}(:(${tags}))?@sha256:[0-9a-f]{64}" "${file}" || return 1
  sed -E -i -e "s#${r}:(${tags})@sha256:[0-9a-f]{64}#${repo}:${tag}@${ref##*@}#g" \
    -e "s#${r}@sha256:[0-9a-f]{64}#${repo}@${ref##*@}#g" "${file}"
}

# retarget_repo REPO TREE LOCK moves the files of REPO's clone TREE that watch.lock names to LOCK's pins,
# and sets moved to the pins that moved.
retarget_repo() {
  local repo="$1" tree="$2" lock="$3" name policy note target path ref tags file files
  : >"${work}/moved"
  while read -r name policy note; do
    while read -r target; do
      [ "${target%%:*}" = "${repo}" ] || continue
      path="${target#*:}"
      ref="$(sed -n "s/^${name}=//p" "${lock}")"
      tags="$(ere "$(sed -E 's/^[^@]*:([^:@]+)@.*$/\1/' <<<"${ref}")")"
      [ "${policy}" != release ] || tags='v?[0-9]+\.[0-9]+\.[0-9]+'
      files="$(git -C "${tree}" ls-files -- ":(glob)${path}")"
      [ -n "${files}" ] || { echo "${repo}: ${path}, which watch.lock names for ${name}, matches no file" >&2; failed=1; continue; }
      while read -r file; do
        retarget "${tree}/${file}" "${ref}" "${tags}" ||
          { echo "${repo}: ${file}, which watch.lock names for ${name}, does not pin its image" >&2; failed=1; continue; }
        git -C "${tree}" diff --quiet -- "${file}" || echo "${name}" >>"${work}/moved"
      done <<<"${files}"
    done < <(targets "${note}")
  done < <(entries)
  mapfile -t moved < <(sort -u "${work}/moved")
}

# close_pr FULL NUMBER BRANCH WHY comments WHY on a watch PR, closes it and deletes its branch.
close_pr() {
  jq -n --arg b "$4" '{body: $b}' | gh_api POST "/repos/$1/issues/$2/comments" - >/dev/null
  jq -n '{state: "closed"}' | gh_api PATCH "/repos/$1/pulls/$2" - >/dev/null
  gh_api DELETE "/repos/$1/git/refs/heads/$3" >/dev/null
}

# supersede REPO NUMBER closes REPO's watch PRs that PR NUMBER, on branch name, supersedes.
supersede() {
  local open f
  while read -r open f; do
    [ -n "${open}" ] || continue
    close_pr "${gh_org}/$1" "${open}" "${f}" "Superseded by #$2, which takes what the watch now finds."
    echo "$1: closed PR ${open} (${f}), which PR $2 (${name}) supersedes"
  done <<<"${others}"
}

# open_pr REPO TREE TITLE BODY commits TREE's changes to REPO's main as a watch PR, or closes REPO's watch PRs when it has none.
open_pr() {
  local repo="$1" tree="$2" title="$3" body="$4" full="${gh_org}/$1" pulls name others open sha bad new pr number stale="" specs=() f
  GH_TOKEN="$(gh_app_token "${BOT_APP_ID:?}" "${BOT_APP_KEY:?}" '{"contents":"write","pull_requests":"write","workflows":"write"}' "${repo}")"
  export GH_TOKEN
  pulls="$(gh_api GET "/repos/${full}/pulls?state=open&per_page=100" | jq '[.[] | select(.base.ref == "main" and (.head.ref | startswith("watch/")))]')"
  if git -C "${tree}" diff --quiet; then
    name=""
  else
    name="watch/$(git -C "${tree}" diff | sha256sum | cut -c1-12)"
  fi
  others="$(jq -r --arg n "${name}" '.[] | select(.head.ref != $n) | "\(.number) \(.head.ref)"' <<<"${pulls}")"
  if [ -z "${name}" ]; then
    while read -r open f; do
      [ -n "${open}" ] || continue
      close_pr "${full}" "${open}" "${f}" "Nothing is left to take: main already has what this PR moves."
      echo "${repo}: closed PR ${open} (${f}), as nothing is left to take"
    done <<<"${others}"
    echo "${repo}: nothing to take"
    return 0
  fi
  read -r open sha < <(jq -r --arg n "${name}" '.[] | select(.head.ref == $n) | "\(.number) \(.head.sha)"' <<<"${pulls}") || true
  if [ -n "${open}" ]; then
    # A PR its base has moved away from cannot merge: open it again on the new base.
    if [ "$(gh_api GET "/repos/${full}/pulls/${open}" | jq -r .mergeable)" != false ]; then
      supersede "${repo}" "${open}"
      bad="$(gh_api GET "/repos/${full}/commits/${sha}/check-runs?per_page=100" |
        jq -r '[.check_runs[] | select((.name | contains("hand-off") | not) and .status == "completed" and .conclusion != "success" and .conclusion != "skipped") | .name] | join(", ")')"
      if [ -n "${bad}" ]; then
        echo "${repo}: PR ${open} (${name}) needs a maintainer: ${bad}" >&2
        return 1
      fi
      echo "${repo}: ${name} is open as PR ${open}"
      return 0
    fi
    close_pr "${full}" "${open}" "${name}" "This no longer merges into main, so the watch opens it again on main."
    echo "${repo}: closed PR ${open} (${name}), which no longer merges"
    stale="${open}"
  fi
  while read -r f; do
    specs+=("${f}=${tree}/${f}")
  done < <(git -C "${tree}" diff --name-only)
  new="$(gh_commit "${full}" main "${title}" "${specs[@]}")"
  jq -n --arg r "refs/heads/${name}" --arg s "${new}" '{ref: $r, sha: $s}' | gh_api POST "/repos/${full}/git/refs" - >/dev/null
  pr="$(jq -n --arg t "${title}" --arg h "${name}" --arg d "${body}" '{title: $t, head: $h, base: "main", body: $d}' |
    gh_api POST "/repos/${full}/pulls" -)"
  number="$(jq -r .number <<<"${pr}")"
  echo "${repo}: PR ${number}: ${title}"
  [ -z "${stale}" ] || jq -n --arg b "Opened again on main as #${number}." '{body: $b}' |
    gh_api POST "/repos/${full}/issues/${stale}/comments" - >/dev/null
  supersede "${repo}" "${number}"
}

took=() body="" want=""
while IFS=$'\037' read -r _ pin policy state pinned _ latest _ take problem; do
  [ "${state}" = stale ] || continue
  case "${policy}" in
    follow | release)
      if ! grep -qE "^${pin}=" "${ci}/images.lock" || [[ "${take}" != *@sha256:* ]]; then
        echo "ci: the watch offers ${pin} ${take:-nothing}, which images.lock cannot take" >&2
        failed=1
        continue
      fi
      sed -i "s#^${pin}=.*#${pin}=${take}#" "${ci}/images.lock"
      took+=("${pin} ${latest}")
      ;;
    minor)
      line="${pin}_${latest//./_}"
      ! grep -qE "^${line}=" "${ci}/images.lock" || continue
      workflow="${ci}/.github/workflows/sealhouse-nightly.yaml"
      matrix="^ *version: \[.*'$(ere "${pinned}")'\]$"
      if [ "$(grep -cE "${matrix}" "${workflow}")" != 1 ] || [[ "${take}" != *@sha256:* ]]; then
        echo "ci: ${line} needs a maintainer: the nightly has no one version matrix ending at ${pinned}, or the watch offers no image" >&2
        failed=1
        continue
      fi
      awk -v f="^${pin}_[0-9]+_[0-9]+=" -v l="${line}=${take}" '!done && $0 ~ f { print l; done = 1 } { print }' \
        "${ci}/images.lock" >"${work}/images.lock"
      cp "${work}/images.lock" "${ci}/images.lock"
      sed -E -i "/${matrix}/s/\]$/, '${latest}']/" "${workflow}"
      took+=("${line}")
      ;;
    go) want="${take#Go }" ;;
  esac
  body+="- ${problem}"$'\n'
done < <(tail -n +2 "${rows}" | tr '\t' '\037')

builder="$(sed -n 's/^HI_GO_BUILDER=//p' "${ci}/images.lock")"
if [ -n "${builder}" ]; then
  read -r scan _ < <(sed -n 's/^GO=//p' "${ci}/tools.lock")
  build="$(crane config "${builder}" | jq -r '.config.Env[]' | sed -n 's/^GOLANG_VERSION=//p')"
  [ -n "${build}" ] || { echo "ci: ${builder} names no GOLANG_VERSION" >&2; exit 1; }
  if [ -n "${want}" ] && [ "$(printf '%s\n' "${build}" "${want}" | sort -V | tail -1)" != "${build}" ]; then
    echo "ci: Go ${want} fixes vulnerabilities the scans reach, and HI_GO_BUILDER builds with Go ${build}: waiting for its tag to build with Go ${want}"
  fi
  if [ "${build}" != "${scan}" ]; then
    if [ "$(printf '%s\n' "${build}" "${scan}" | sort -V | tail -1)" = "${build}" ]; then
      sum="$(curl -fsSL --retry 3 "${downloads}" | jq -r --arg v "go${build}" \
        'first(.[] | select(.version == $v) | .files[] | select(.os == "linux" and .arch == "amd64" and .kind == "archive") | .sha256) // empty')"
      [ -n "${sum}" ] || { echo "ci: no linux-amd64 archive of Go ${build} to check" >&2; exit 1; }
      sed -i "s/^GO=.*/GO=${build} ${sum}/" "${ci}/tools.lock"
      took+=("Go ${build}")
    else
      echo "ci: HI_GO_BUILDER builds with Go ${build}, older than tools.lock's ${scan}: it needs a maintainer" >&2
      failed=1
    fi
  fi
fi

retarget_repo ci "${ci}" "${ci}/images.lock"
for name in "${moved[@]}"; do
  printf '%s\n' "${took[@]}" | grep -q "^${name} " || took+=("${name}")
done
[ "${#took[@]}" -eq 0 ] || body="ci's watch found:"$'\n'"${body}"
open_pr ci "${ci}" "Update $(join "${took[@]}")" "${body}" || failed=1

operator="${work}/secure-sign-pqc-operator"
git clone -q --filter=blob:none -b main "${base_url}/secure-sign-pqc-operator.git" "${operator}"
retarget_repo secure-sign-pqc-operator "${operator}" "${work}/merged.lock"
s=""
[ "${#moved[@]}" -le 1 ] || s=s
open_pr secure-sign-pqc-operator "${operator}" "Take ci's $(join "${moved[@]}") pin${s}" \
  "$(for name in "${moved[@]}"; do echo "- \`$(grep "^${name}=" "${work}/merged.lock")\`"; done)" || failed=1
exit "${failed}"
