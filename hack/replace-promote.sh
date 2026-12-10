#!/usr/bin/env bash
# replace-promote.sh takes every consumer of a replaces.lock line a maintainer set to promote=vX.Y.Z to that
# upstream release, through a PR that drops the replace, then deletes the line once no consumer replaces the module.
# replace-promote.sh --check [FILE] checks that each promote=vX.Y.Z is an upstream release tag, and each carry=N a merged
# PR on the line's fork.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "${root}/hack/lib.sh"
# shellcheck disable=SC1091
source "${root}/hack/github.sh"
# shellcheck disable=SC1091
source "${root}/hack/replace-lib.sh"

forks="${FORKS_LOCK:-${root}/forks.lock}"
base_url="${SEALHOUSE_GIT_BASE:-https://github.com/${gh_org}}"

# promotions [FILE] prints "<module> <fork module> <release>" for each promote= line.
promotions() { replaces_inventory "$@" | awk '$4 ~ /^promote=/ { print $1, $2, substr($4, 9) }'; }

# carries [FILE] prints "<module> <fork module> <PR>" for each carry= line.
carries() { replaces_inventory "$@" | awk '$4 ~ /^carry=/ { print $1, $2, substr($4, 7) }'; }

# fork_pr FORK_MODULE PR fails unless PR is merged on the line's fork.
fork_pr() {
  local fork state
  fork="$(cut -d/ -f3 <<<"$1")"
  grep -q "^${fork} " "${forks}" || { echo "$1: ${fork} is not in forks.lock" >&2; return 1; }
  state="$(upstream_pr "${gh_org}/${fork}" "$2" | jq -r .state)" || return 1
  [ "${state}" = merged ] || { echo "$1: carry=$2, but ${fork}'s PR $2 is ${state}" >&2; return 1; }
}

# upstream_tag FORK_MODULE RELEASE fails unless the fork holds RELEASE's tag, which the sync mirrors from upstream.
upstream_tag() {
  local fork prefix
  fork="$(cut -d/ -f3 <<<"$1")"
  grep -q "^${fork} " "${forks}" || { echo "$1: ${fork} is not in forks.lock" >&2; return 1; }
  prefix="$(tag_prefix "$(fork_subdir "$1")")"
  if [ -z "$(git ls-remote --tags "${base_url}/${fork}.git" "refs/tags/${prefix}$2")" ]; then
    echo "$1: promote=$2, but ${fork} has no upstream tag ${prefix}$2" >&2
    return 1
  fi
}

# consumers prints "<repo> <base>" for every fork and the operator.
consumers() {
  grep -v '^#' "${forks}" | awk '{ print $1, "rhtas/main" }'
  echo "secure-sign-pqc-operator main"
}

# pins_know KIND fails unless every consumer's PR lane pins a ci that reads KIND lines, promote= or carry=: an older
# one refuses the line, and with it every PR on that consumer.
pins_know() {
  local kind="$1" repo base dir pin bad=0
  dir="$(mktemp -d)"
  while read -r repo base; do
    git clone -q --depth 1 --filter=blob:none --no-checkout -b "${base}" "${base_url}/${repo}.git" "${dir}/${repo}" ||
      { echo "${repo}: cannot clone its ${base}" >&2; bad=1; continue; }
    pin="$(git -C "${dir}/${repo}" show HEAD:.github/workflows/sealhouse-pr.yaml 2>/dev/null |
      sed -nE "s#.*${ci_org}/ci/\\.github/workflows/pr\\.yaml@([0-9a-f]{40}).*#\\1#p" | head -1)"
    if [ -z "${pin}" ]; then
      echo "${repo}: no ci pin in its ${base}'s .github/workflows/sealhouse-pr.yaml" >&2
      bad=1
    elif ! git -C "${root}" show "${pin}:hack/lib.sh" 2>/dev/null | grep -qF "${kind}"; then
      echo "${repo}: its ${base} pins ci ${pin:0:12}, which refuses ${kind} lines; merge its ci-pin PR first" >&2
      bad=1
    fi
  done < <(consumers)
  rm -rf "${dir}"
  return "${bad}"
}

if [ "${1:-}" = --check ]; then
  bad=0
  [ -z "$(promotions "${@:2}")" ] || pins_know promote= || bad=1
  [ -z "$(carries "${@:2}")" ] || pins_know carry= || bad=1
  while read -r module fork_module release; do
    upstream_tag "${fork_module}" "${release}" || bad=1
  done < <(promotions "${@:2}")
  while read -r module fork_module pr; do
    fork_pr "${fork_module}" "${pr}" || bad=1
  done < <(carries "${@:2}")
  exit "${bad}"
fi

work="$(mktemp -d)"
trap 'chmod -R u+w "${work}" 2>/dev/null; rm -rf "${work}"' EXIT
export GOMODCACHE="${GOMODCACHE:-${work}/modcache}"

# take REPO BASE MODULE RELEASE NAME opens PR NAME on REPO's BASE taking MODULE to RELEASE without its replace.
# It returns 0 once REPO neither replaces MODULE nor builds with one older than RELEASE, 3 while NAME is open, 1 on error.
# A go.mod none of whose packages uses MODULE only drops the replace.
take() {
  local repo="$1" base="$2" module="$3" release="$4" name="$5" full="${gh_org}/$1" tree pulls open sha bad
  local gomod dir have old_version gets="" specs=() f headline body message new pr
  GH_TOKEN="$(gh_app_token "${BOT_APP_ID:?}" "${BOT_APP_KEY:?}" '{"contents":"write","pull_requests":"write"}' "${repo}")" || return 1
  export GH_TOKEN
  pulls="$(gh_api GET "/repos/${full}/pulls?state=open&per_page=100")" || return 1
  read -r open sha < <(jq -r --arg n "${name}" --arg b "${base}" '.[] | select(.head.ref == $n and .base.ref == $b) | "\(.number) \(.head.sha)"' <<<"${pulls}") || true
  # A PR its base has moved away from cannot merge: open it again on the new base.
  if [ -n "${open:-}" ] && [ "$(gh_api GET "/repos/${full}/pulls/${open}" | jq -r .mergeable)" = false ]; then
    jq -n '{state: "closed"}' | gh_api PATCH "/repos/${full}/pulls/${open}" - >/dev/null || return 1
    gh_api DELETE "/repos/${full}/git/refs/heads/${name}" >/dev/null || return 1
    echo "${repo}: closed PR ${open} (${name}), which no longer merges"
    open=""
  fi
  if [ -n "${open:-}" ]; then
    bad="$(gh_api GET "/repos/${full}/commits/${sha}/check-runs?per_page=100" |
      jq -r '[.check_runs[] | select((.name | contains("hand-off") | not) and .status == "completed" and .conclusion != "success" and .conclusion != "skipped") | .name] | join(", ")')" || return 1
    if [ -n "${bad}" ]; then
      echo "${repo}: PR ${open} (${name}) needs a maintainer: ${bad}" >&2
      return 1
    fi
    echo "${repo}: PR ${open} (${name}) is open"
    return 3
  fi
  tree="${work}/${repo}-${name##*/}"
  git clone -q --filter=blob:none -b "${base}" "${base_url}/${repo}.git" "${tree}" || return 1
  # Nested modules first, as a sync replays them.
  while read -r gomod; do
    dir="$(dirname "${gomod}")"
    old_version="$(go mod edit -json "${tree}/${gomod}" |
      jq -r --arg m "${module}" 'first(.Replace // [] | .[] | select(.Old.Path == $m and (.New.Version // "") != "") | .Old.Version // "-") // empty')"
    if [ -n "${old_version}" ]; then
      [ "${old_version}" = - ] && old_version=""
      go mod edit -dropreplace="${module}${old_version:+@${old_version}}" "${tree}/${gomod}" || return 1
    fi
    have="$(go -C "${tree}/${dir}" list -m -mod=mod -f '{{.Path}} {{.Version}}' all 2>/dev/null | awk -v m="${module}" '$1 == m { print $2 }')" ||
      { echo "${repo}: go list -m all in ${dir} failed" >&2; return 1; }
    # A go.mod that uses no package of MODULE keeps the older one in its graph, which tidy would leave.
    if [ -n "${have}" ] && ! GOFLAGS=-mod=mod promote_met "${tree}/${dir}" "${module}" "promote=${release}" "${have}"; then
      if ! { go -C "${tree}/${dir}" get "${module}@${release}" >/dev/null 2>&1 && go -C "${tree}/${dir}" mod tidy >/dev/null 2>&1; }; then
        echo "${repo}: go get ${module}@${release} in ${dir} failed" >&2
        return 1
      fi
      gets+="${dir} ${module}@${release}"$'\n'
    elif [ -n "$(git -C "${tree}" status --porcelain -- "${gomod}")" ]; then
      go -C "${tree}/${dir}" mod tidy >/dev/null 2>&1 || { echo "${repo}: go mod tidy in ${dir} failed" >&2; return 1; }
    else
      # The go list above adds go.sum lines tidy leaves out where no package uses MODULE.
      git -C "${tree}" checkout -q -- "${dir}/go.sum" 2>/dev/null || rm -f "${tree}/${dir}/go.sum"
    fi
  done < <(git -C "${tree}" ls-files '*go.mod' 'go.mod' | grep -v '/testdata/' | LC_ALL=C sort -r)
  while read -r f; do
    specs+=("${f}=${tree}/${f}")
  done < <(git -C "${tree}" status --porcelain -- ':(glob)**/go.mod' ':(glob)**/go.sum' | cut -c4-)
  if [ "${#specs[@]}" -eq 0 ]; then
    echo "${repo}: takes ${module} from upstream"
    return 0
  fi
  if [ "${base}" = rhtas/main ]; then
    headline="UPSTREAM: <drop>: Take ${module} ${release}"
    # The sync redoes the bump; a fork that only drops the replace has the replaces carry do that.
    if [ -n "${gets}" ]; then body="$(sed '/^$/d; s/^/Go-Get: /' <<<"${gets}")"; else body="Go-Replaces: replaces.lock"; fi
  else
    headline="Take ${module} ${release}"
    body=""
  fi
  message="${headline}${body:+$'\n\n'${body}}"
  # The caller tests take's status, which turns off set -e here, so each step checks its own.
  new="$(gh_commit "${full}" "${base}" "${message}" "${specs[@]}")" || return 1
  # A branch left by a PR someone closed would stop the new one.
  gh_api DELETE "/repos/${full}/git/refs/heads/${name}" >/dev/null 2>&1 || true
  jq -n --arg r "refs/heads/${name}" --arg s "${new}" '{ref: $r, sha: $s}' | gh_api POST "/repos/${full}/git/refs" - >/dev/null || return 1
  pr="$(jq -n --arg t "${headline}" --arg h "${name}" --arg b "${base}" \
    --arg d "ci's replaces.lock promotes ${module} to upstream ${release}: this drops its replace." \
    '{title: $t, head: $h, base: $b, body: $d}' | gh_api POST "/repos/${full}/pulls" -)" || return 1
  # The squash keeps the trailers, which a sync needs to regenerate the carry.
  gh_graphql "mutation(\$id: ID!) { enablePullRequestAutoMerge(input: {pullRequestId: \$id, mergeMethod: SQUASH, commitHeadline: $(jq -n --arg s "${headline}" '$s'), commitBody: $(jq -n --arg s "${body}" '$s')}) { clientMutationId } }" \
    "$(jq -r .node_id <<<"${pr}")" || return 1
  echo "${repo}: PR $(jq -r .number <<<"${pr}"): ${name}"
  return 3
}

# drop_line MODULE RELEASE opens ci's PR deleting MODULE's replaces.lock line.
drop_line() {
  local module="$1" release="$2" slug ref title new pr
  GH_TOKEN="$(gh_app_token "${BOT_APP_ID:?}" "${BOT_APP_KEY:?}" '{"contents":"write","pull_requests":"write"}' ci)"
  export GH_TOKEN
  slug="$(tr -c 'a-zA-Z0-9.\n' - <<<"${module}")"
  ref="replaces-lock/${slug}-${release}-promoted"
  if [ "$(gh_api GET "/repos/${gh_org}/ci/pulls?state=open&per_page=100" | jq --arg r "${ref}" '[.[] | select(.head.ref == $r)] | length')" -gt 0 ]; then
    echo "ci: ${ref} is open"
    return 0
  fi
  gh_file "${gh_org}/ci" replaces.lock >"${work}/current"
  awk -v m="${module}" '$1 != m' "${work}/current" >"${work}/next"
  cmp -s "${work}/current" "${work}/next" && return 0
  title="replaces.lock: drop ${module}, its consumers take upstream ${release}"
  new="$(gh_commit "${gh_org}/ci" main "${title}" "replaces.lock=${work}/next")"
  jq -n --arg r "refs/heads/${ref}" --arg s "${new}" '{ref: $r, sha: $s}' | gh_api POST "/repos/${gh_org}/ci/git/refs" - >/dev/null
  pr="$(jq -n --arg t "${title}" --arg h "${ref}" '{title: $t, head: $h, base: "main"}' | gh_api POST "/repos/${gh_org}/ci/pulls" -)"
  gh_graphql 'mutation($id: ID!) { enablePullRequestAutoMerge(input: {pullRequestId: $id, mergeMethod: SQUASH}) { clientMutationId } }' \
    "$(jq -r .node_id <<<"${pr}")"
  echo "ci PR $(jq -r .number <<<"${pr}"): ${title}"
}

failed=0
while read -r module fork_module release; do
  upstream_tag "${fork_module}" "${release}" || { failed=1; continue; }
  name="replaces/promote-$(tr -c 'a-zA-Z0-9.\n' - <<<"${module}")-${release}"
  left=0
  while read -r repo base; do
    rc=0
    take "${repo}" "${base}" "${module}" "${release}" "${name}" || rc=$?
    case "${rc}" in
      0) ;;
      3) left=1 ;;
      *) left=1 failed=1 ;;
    esac
  done < <(consumers)
  if [ "${left}" -eq 0 ]; then
    drop_line "${module}" "${release}" || failed=1
  else
    echo "${module}: waiting for its consumers to take upstream ${release}"
  fi
done < <(promotions)
exit "${failed}"
