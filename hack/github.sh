# GitHub API helpers. Source, do not execute.

gh_api_url="${GITHUB_API_URL:-https://api.github.com}"
# A blip in GitHub's API, a 5xx or 429, is retried with doubling waits for up to about four minutes.
read -ra gh_retry <<<"${SEALHOUSE_API_RETRY:---retry 8 --retry-max-time 240}"
# shellcheck source=hack/org.sh
source "$(dirname "${BASH_SOURCE[0]}")/org.sh"
gh_review_team="${SEALHOUSE_REVIEW_TEAM:-maintainers}"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# gh_app_jwt APP_ID KEY prints a ten-minute App JWT.
gh_app_jwt() {
  local now head body sig
  now="$(date +%s)"
  head="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
  body="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "$1" | b64url)"
  sig="$(printf '%s.%s' "${head}" "${body}" | openssl dgst -sha256 -sign <(printf '%s\n' "$2") -binary | b64url)"
  printf '%s.%s.%s\n' "${head}" "${body}" "${sig}"
}

# gh_app_token APP_ID KEY PERMISSIONS_JSON REPO... prints a token limited to REPOs and PERMISSIONS_JSON.
gh_app_token() {
  local id="$1" key="$2" perms="$3" jwt installation token
  shift 3
  jwt="$(gh_app_jwt "${id}" "${key}")"
  installation="$(GH_TOKEN="${jwt}" gh_api GET "/orgs/${gh_org}/installation" | jq -r .id)"
  [ -n "${installation}" ] && [ "${installation}" != null ] || { echo "no installation of App ${id} on ${gh_org}" >&2; return 1; }
  token="$(jq -n --argjson p "${perms}" '{permissions: $p, repositories: $ARGS.positional}' --args "$@" |
    GH_TOKEN="${jwt}" gh_api POST "/app/installations/${installation}/access_tokens" - | jq -r .token)"
  [ -n "${token}" ] && [ "${token}" != null ] || { echo "no token from App ${id}" >&2; return 1; }
  [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::${token}" >&2
  printf '%s\n' "${token}"
}

# gh_api METHOD PATH [BODY | -] uses GH_TOKEN and prints the response.
gh_api() {
  local method="$1" path="$2" body="${3:-}" args=()
  [ -z "${body}" ] || args=(--data-binary "@-")
  if [ "${body}" = - ]; then body="$(cat)"; fi
  printf '%s' "${body}" | curl -fsS "${gh_retry[@]}" -X "${method}" "${args[@]}" \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "${GH_TOKEN}") \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    "${gh_api_url}${path}"
}

# gh_branch REPO NAME SHA creates branch NAME at SHA, or moves it there when it exists: a retried call, or an earlier
# run that failed after creating it, leaves it behind.
gh_branch() {
  local err
  err="$(mktemp)"
  if ! jq -n --arg r "refs/heads/$2" --arg s "$3" '{ref: $r, sha: $s}' | gh_api POST "/repos/$1/git/refs" - >/dev/null 2>"${err}" &&
    ! jq -n --arg s "$3" '{sha: $s, force: true}' | gh_api PATCH "/repos/$1/git/refs/heads/$2" - >/dev/null; then
    cat "${err}" >&2
    rm -f "${err}"
    return 1
  fi
  rm -f "${err}"
}

# gh_pr REPO reads a pull request's JSON and prints the PR it opens, or the one already open from the same head to the
# same base: a retried call, or an earlier run that failed after opening it, leaves it behind.
gh_pr() {
  local body err pr
  body="$(cat)" err="$(mktemp)"
  if ! pr="$(printf '%s' "${body}" | gh_api POST "/repos/$1/pulls" - 2>"${err}")"; then
    pr="$(gh_api GET "/repos/$1/pulls?state=open&per_page=100" |
      jq --argjson b "${body}" '[.[] | select(.head.ref == $b.head and .base.ref == $b.base)][0] // empty')" || pr=""
    [ -n "${pr}" ] || { cat "${err}" >&2; rm -f "${err}"; return 1; }
  fi
  rm -f "${err}"
  printf '%s\n' "${pr}"
}

# gh_file REPO PATH prints a file from the default branch, or nothing if it is absent.
gh_file() {
  local out code
  out="$(mktemp)"
  code="$(curl -sS "${gh_retry[@]}" -o "${out}" -w '%{http_code}' \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "${GH_TOKEN}") \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    "${gh_api_url}/repos/$1/contents/$2")"
  case "${code}" in
    200) jq -r .content "${out}" | base64 -d ;;
    404) ;;
    *) echo "GET $1 $2: ${code}" >&2; rm -f "${out}"; return 1 ;;
  esac
  rm -f "${out}"
}

# gh_disable_foreign_workflows REPO disables every active workflow but sealhouse-*.yaml and GitHub's dynamic ones.
gh_disable_foreign_workflows() {
  local repo="$1" id path
  gh_api GET "/repos/${repo}/actions/workflows?per_page=100" |
    jq -r '.workflows[] | select(.state == "active" and (.path | test("^\\.github/workflows/sealhouse-|^dynamic/") | not)) | "\(.id) \(.path)"' |
    while read -r id path; do
      gh_api PUT "/repos/${repo}/actions/workflows/${id}/disable" >/dev/null
      echo "${repo#*/}: disabled ${path}"
    done
}

# gh_request_review REPO NUMBER asks the review team for a review, and only warns if GitHub refuses.
gh_request_review() {
  jq -n --arg t "${gh_review_team}" '{team_reviewers: [$t]}' | gh_api POST "/repos/$1/pulls/$2/requested_reviewers" - >/dev/null ||
    echo "::warning::could not request a review from ${gh_org}/${gh_review_team} on $1#$2" >&2
}

# gh_graphql QUERY ID runs a mutation on one node id.
gh_graphql() {
  local out
  out="$(jq -n --arg q "$1" --arg id "$2" '{query: $q, variables: {id: $id}}' | gh_api POST /graphql -)"
  jq -e '.errors == null' <<<"${out}" >/dev/null || { echo "GraphQL: $(jq -c .errors <<<"${out}")" >&2; return 1; }
}

# gh_commit REPO BRANCH MESSAGE PATH=FILE... commits files on BRANCH's head through the API,
# which GitHub signs, and prints the new commit. It moves no ref.
gh_commit() {
  local repo="$1" branch="$2" message="$3" head tree entries='[]' spec path file blob commit
  shift 3
  head="$(gh_api GET "/repos/${repo}/git/ref/heads/${branch}" | jq -r .object.sha)"
  tree="$(gh_api GET "/repos/${repo}/git/commits/${head}" | jq -r .tree.sha)"
  for spec in "$@"; do
    path="${spec%%=*}"
    file="${spec#*=}"
    blob="$(jq -Rs '{content: ., encoding: "utf-8"}' "${file}" | gh_api POST "/repos/${repo}/git/blobs" - | jq -r .sha)"
    entries="$(jq --arg p "${path}" --arg b "${blob}" '. + [{path: $p, mode: "100644", type: "blob", sha: $b}]' <<<"${entries}")"
  done
  tree="$(jq -n --arg t "${tree}" --argjson e "${entries}" '{base_tree: $t, tree: $e}' |
    gh_api POST "/repos/${repo}/git/trees" - | jq -r .sha)"
  commit="$(jq -n --arg m "${message}" --arg t "${tree}" --arg p "${head}" '{message: $m, tree: $t, parents: [$p]}' |
    gh_api POST "/repos/${repo}/git/commits" - | jq -r .sha)"
  printf '%s\n' "${commit}"
}

# replace_retry REPO BASE SHA CHECKS passes when the failed CHECKS of head SHA failed only at the PR lane's Replaces
# step, and BASE has since merged a replaces PR that SHA lacks: a retry on BASE should pass.
replace_retry() {
  local id failed replaces=0
  for id in $(jq -r '.[] | select(.conclusion != "success" and .conclusion != "skipped") | .id' <<<"$4"); do
    failed="$(gh_api GET "/repos/$1/actions/jobs/${id}" | jq -r '[.steps // [] | .[] | select(.conclusion == "failure") | .name] | join(",")')" || return 1
    case "${failed}" in
      Replaces) replaces=1 ;;
      # The PR lane's pr job, which fails whenever one of the jobs it waits for did.
      "Checks and e2e") ;;
      *) return 1 ;;
    esac
  done
  [ "${replaces}" -eq 1 ] || return 1
  gh_api GET "/repos/$1/compare/$3...$2" |
    jq -e 'any(.commits // [] | .[]; .author.login == "sealhouse-bot[bot]" and
      (.commit.message | split("\n")[0] | test("^(UPSTREAM: <drop>: )?Replace modules as ci.s replaces\\.lock ([0-9a-f]+ )?asks$")))' >/dev/null
}
