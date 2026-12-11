#!/usr/bin/env bash
# status.sh prints what waits on a maintainer, the active workflow runs, the timer chain and the open PRs across the org,
# with your gh login.
set -euo pipefail

# shellcheck source=hack/org.sh
source "$(dirname "$0")/org.sh"
org="${gh_org}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Each repository lists its own open PRs: the search index can lag a PR's opening or closing by hours. The pages are
# sized to the org, as GraphQL charges for every PR a query could return; a full page fails rather than drop PRs.
# shellcheck disable=SC2016 # GraphQL variables
gh api graphql -f org="${org}" -f query='
  query($org: String!) { organization(login: $org) { repositories(first: 30, isArchived: false) { totalCount nodes { name
    pullRequests(states: OPEN, first: 20) { totalCount nodes {
    number title url isDraft createdAt reviewDecision headRefName author { login }
    commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
      ... on CheckRun { name status conclusion completedAt } ... on StatusContext { name: context state createdAt } } } } } } } } } } } } }' >"${work}/graphql.json"
jq -e '.data.organization.repositories | .totalCount <= 30 and all(.nodes[]; .pullRequests.totalCount <= 20)' "${work}/graphql.json" >/dev/null ||
  { echo "status: more repositories or open PRs than one page holds: raise the page sizes" >&2; exit 1; }
jq '[.data.organization.repositories.nodes[] | .name as $repo | .pullRequests.nodes[] | {repo: $repo, number, title, url, draft: .isDraft, created: .createdAt,
    review: (.reviewDecision // "NONE"), ref: .headRefName, author: .author.login,
    checks: ([.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [] | .[]
      | select(.name | test("sync-merge-guard|hand-off") | not)] as $c   # the guard fails on a sync PR by design
      | if ($c | length) == 0 then "NONE"
        elif any($c[]; ((.status // "COMPLETED") != "COMPLETED" and .conclusion == null) or .state == "PENDING") then "PENDING"
        elif any($c[]; (.conclusion // .state) | IN("SUCCESS", "SKIPPED", "NEUTRAL") | not) then "FAILURE"
        else "SUCCESS" end),
    finished: ([.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [] | .[] | .completedAt // .createdAt // empty] | max)}]
    | sort_by(.repo, .number)' "${work}/graphql.json" >"${work}/prs.json"

gh api --paginate "/orgs/${org}/repos?per_page=100" --jq '.[] | select(.archived | not) | .name' | sort >"${work}/repos"
[ -s "${work}/repos" ] || { echo "status: ${org} has no repositories; set SEALHOUSE_ORG or update ci" >&2; exit 1; }
while read -r repo; do
  gh api "/repos/${org}/${repo}/actions/runs?per_page=50" \
    --jq "[.workflow_runs[] | {repo: \"${repo}\", workflow: (.path | split(\"/\") | last), name, event, branch: .head_branch,
      status, conclusion, created: .created_at, url: .html_url}
      | select(.status != \"completed\" or .workflow == \"sealhouse-timer.yaml\")]" \
    >"${work}/runs-${repo}.json" &
done <"${work}/repos"
wait
# A timer link is always running, and waits in the timer environment, so it is shown apart.
jq -s 'add // [] | sort_by(.created)' "${work}"/runs-*.json >"${work}/all-runs.json"
jq '[.[] | select(.workflow == "sealhouse-timer.yaml" and .repo == "ci")]' "${work}/all-runs.json" >"${work}/timer.json"
jq '[.[] | select((.workflow == "sealhouse-timer.yaml" and .repo == "ci") | not)]' "${work}/all-runs.json" >"${work}/runs.json"

# bot-merge.sh merges these once they are green, so they wait on no one unless one stays green and open for an hour.
age='def selfmerge: .author == "sealhouse-bot" and (.ref | test("^(ci-pin|replaces|vulns|bump|watch)/"));
  def unmerged: selfmerge and .checks == "SUCCESS" and .finished != null and (now - (.finished | fromdateiso8601)) > 3600;
  def age: (now - (fromdateiso8601)) | if . < 3600 then "\(. / 60 | floor)m" elif . < 172800 then "\(. / 3600 | floor)h" else "\(. / 86400 | floor)d" end;'
table() { local rows; rows="$(cat)"; if [ -n "${rows}" ]; then column -t -s $'\t' <<<"${rows}" | sed 's/^/  /'; else echo "  none"; fi; }

echo "Needs a maintainer"
{
  jq -r "${age}"' .[] | select((.draft | not) and (((.review == "REVIEW_REQUIRED" or .review == "CHANGES_REQUESTED") and (selfmerge | not)) or .checks == "FAILURE" or .checks == "ERROR" or unmerged))
    | [ "\(.repo)#\(.number)", (if unmerged then "bot not merging" elif .review == "REVIEW_REQUIRED" then "review" elif .review == "CHANGES_REQUESTED" then "changes" else "checks " + (.checks | ascii_downcase) end),
        .author, (.created | age), .title, .url ] | @tsv' "${work}/prs.json"
  jq -r "${age}"' .[] | select(.status == "waiting") | [.repo, "run waiting", .name, (.created | age), .branch, .url] | @tsv' "${work}/runs.json"
} | table

echo
echo "Active runs"
jq -r "${age}"' .[] | [.repo, .name, .event, .branch, .status, (.created | age), .url] | @tsv' "${work}/runs.json" | table

echo
echo "Timer"
jq -r "${age}"' (map(select(.status != "completed")) | if length == 0 then [["no link running", "", "", ""]] else map([.name, .status, (.created | age), .url]) end),
    (map(select(.status == "completed")) | last // empty | [["last link", .conclusion, (.created | age), .url]])
    | .[] | @tsv' "${work}/timer.json" | table

echo
echo "Open PRs"
jq -r "${age}"' .[] | [ "\(.repo)#\(.number)", (if .draft then "draft" elif selfmerge then "bot merges" else "ready" end), .author,
    "review " + (.review | ascii_downcase), "checks " + (.checks | ascii_downcase), (.created | age), .title ] | @tsv' "${work}/prs.json" | table
