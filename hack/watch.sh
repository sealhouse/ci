#!/usr/bin/env bash
# watch.sh [--check | FINDINGS] reports each images.lock pin that is stale by its watch.lock policy, and Go when it
# needs updating: HI_GO_BUILDER builds with another Go than tools.lock's, or a newer Go fixes a vulnerability the scans
# reach. FINDINGS holds "<repo>: <vulncheck.sh summary line>" lines. It fails only when it cannot tell, or watch.lock
# does not cover images.lock; --check only checks that, without the network. WATCH_ROWS names a TSV file that gets a
# row per pin, for the report and watch-pr.sh.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
images="${WATCH_IMAGES:-${root}/images.lock}"
watches="${WATCH_LOCK:-${root}/watch.lock}"
stale_days="${STALE_DAYS:-7}"
rows="${WATCH_ROWS:-}"
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
problems=""

usage() { echo "usage: $0 [--check | FINDINGS]" >&2; exit 2; }
[ $# -le 1 ] || usage

pin() { sed -n "s/^$1=//p" "${images}" | head -1; }

# entries prints watch.lock's lines without comments.
entries() { grep -vE '^(#|[[:space:]]*$)' "${watches}"; }

# targets NOTE prints the <repo>:<path> words a note starts with: the other files that pin the image.
targets() {
  local w
  for w in $1; do
    [[ "${w}" =~ ^[a-z0-9-]+:[^[:space:]]+$ ]] || break
    echo "${w}"
  done
}

# watch_line NAME prints the watch.lock line for NAME or its family.
watch_line() {
  entries | awk -v n="$1" '$1 == n || index(n, $1 "_") == 1 && substr(n, length($1) + 2) ~ /^[0-9]+_[0-9]+$/ { print; exit }'
}

check() {
  local bad=0 name policy note
  while IFS='=' read -r name _; do
    [ -n "$(watch_line "${name}")" ] || { echo "watch.lock has no line for ${name} in images.lock" >&2; bad=1; }
  done < <(grep -E '^[A-Z0-9_]+=' "${images}")
  while read -r name policy note; do
    grep -qE "^${name}(_[0-9]+_[0-9]+)?=" "${images}" ||
      { echo "watch.lock names ${name}, which images.lock does not pin" >&2; bad=1; }
    case "${policy}" in
      follow | release) grep -qE "^${name}=" "${images}" || { echo "watch.lock: ${policy} needs a ${name}= pin" >&2; bad=1; } ;;
      minor) ;;
      none) [ -n "${note}" ] || { echo "watch.lock: ${name} is not watched without saying why" >&2; bad=1; } ;;
      *) echo "watch.lock: ${name} has no policy ${policy}" >&2; bad=1 ;;
    esac
    while IFS=: read -r repo path; do
      [ "${policy}" != minor ] && [ "${policy}" != none ] ||
        { echo "watch.lock: ${name} is ${policy}, so it cannot name ${repo}:${path}" >&2; bad=1; }
      case "${repo}" in
        ci) compgen -G "${root}/${path}" >/dev/null || { echo "watch.lock: ${name} names ci:${path}, which matches no file" >&2; bad=1; } ;;
        secure-sign-pqc-operator) ;;
        *) echo "watch.lock: ${name} names ${repo}, where watch-pr.sh opens no PRs" >&2; bad=1 ;;
      esac
    done < <(targets "${note}")
  done < <(entries)
  return "${bad}"
}

# problem TEXT reports TEXT and keeps it for the pin's row.
problem() { echo "$1" >&2; problems="${problems:+${problems}; }$1"; }

# row PIN POLICY STATE PINNED PINNED_BUILT LATEST LATEST_BUILT TAKE writes PIN's row with the problems kept for it.
row() {
  local p="${problems}"
  problems=""
  [ -n "${rows}" ] || return 0
  [ -s "${rows}" ] || printf 'date\tpin\tpolicy\tstate\tpinned\tpinned_built\tlatest\tlatest_built\ttake\tproblem\n' >"${rows}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${now}" "$@" "${p//$'\t'/ }" >>"${rows}"
}

# stale NAME REF NOTE reports the pin to take.
stale() { problem "${1}: pin ${1}=${2}${3:+ (${3})}"; }

# labels REF prints REF's version and build-date labels, - for one it lacks.
labels() { crane config "$1" | jq -r '[.config.Labels.version // "-", .config.Labels["build-date"] // "-"] | @tsv'; }

follow() {
  local name="$1" ref="$2" note="$3" tagged="${2%@*}" pv="" pb="" lv="" lb="" behind newer take
  read -r pv pb < <(labels "${ref}") || true
  read -r lv lb < <(labels "${tagged}") || true
  for v in "${pv}" "${pb}" "${lv}" "${lb}"; do
    [ -n "${v}" ] && [ "${v}" != - ] || {
      problem "${name}: ${ref} or ${tagged} has no version or build-date label"
      row "${name}" follow error "${pv}" "${pb}" "${lv}" "${lb}" ""
      return 1
    }
  done
  echo "${name}: pinned ${pv} built ${pb}, ${tagged} ${lv} built ${lb}"
  behind=$((($(date -d "${lb}" +%s) - $(date -d "${pb}" +%s)) / 86400))
  newer="$(printf '%s\n' "${pv}" "${lv}" | sort -V | tail -1)"
  if [ "${newer}" = "${pv}" ] && [ "${behind}" -lt "${stale_days}" ]; then
    row "${name}" follow ok "${pv}" "${pb}" "${lv}" "${lb}" ""
    return 0
  fi
  [ "${newer}" = "${pv}" ] || problem "${name}: ${tagged} has ${lv}, the pin ${pv}"
  [ "${behind}" -lt "${stale_days}" ] || problem "${name}: the pin is ${behind} days behind ${tagged}"
  take="${tagged}@$(crane digest "${tagged}")"
  stale "${name}" "${take}" "${note}"
  row "${name}" follow stale "${pv}" "${pb}" "${lv}" "${lb}" "${take}"
}

release() {
  local name="$1" note="$3" repo="${2%@*}" tag latest take
  tag="${repo##*:}" repo="${repo%:*}"
  latest="$(crane ls "${repo}" | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)"
  echo "${name}: pinned ${tag}, newest release in ${repo} ${latest:-none}"
  [ -n "${latest}" ] || { problem "${name}: ${repo} tags no release"; row "${name}" release error "${tag}" "" "" "" ""; return 1; }
  if [ "$(printf '%s\n' "${tag#v}" "${latest#v}" | sort -V | tail -1)" = "${tag#v}" ]; then
    row "${name}" release ok "${tag}" "" "${latest}" "" ""
    return 0
  fi
  take="${repo}:${latest}@$(crane digest "${repo}:${latest}")"
  stale "${name}" "${take}" "${note}"
  row "${name}" release stale "${tag}" "" "${latest}" "" "${take}"
}

# minor FAMILY NOTE: release tags start with the version (4.22.0_...); -amd64 and -arm64 tags are their halves.
minor() {
  local family="$1" note="$2" line pinned repo tags latest tag
  line="$(grep -E "^${family}_[0-9]+_[0-9]+=" "${images}" | sort -V | tail -1)"
  pinned="$(sed -E "s/^${family}_([0-9]+)_([0-9]+)=.*/\1.\2/" <<<"${line}")"
  repo="$(sed -E 's/^[^=]*=([^@]*):[^:@/]*@.*/\1/' <<<"${line}")"
  tags="$(crane ls "${repo}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+_' | grep -vE -- '-(amd64|arm64)$')" || true
  latest="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"${tags}" | sort -uV | tail -1)"
  echo "${family}: newest pinned ${pinned}, newest in ${repo} ${latest:-none}"
  [ -n "${latest}" ] || { problem "${family}: ${repo} tags no release"; row "${family}" minor error "${pinned}" "" "" "" ""; return 1; }
  if [ "$(printf '%s\n' "${pinned}" "${latest}" | sort -V | tail -1)" = "${pinned}" ]; then
    row "${family}" minor ok "${pinned}" "" "${latest}" "" ""
    return 0
  fi
  problem "${family}: ${repo} tags ${latest}; pin one of these as ${family}_${latest//./_}${note:+, and ${note}}:"
  grep -E "^${latest//./\\.}\." <<<"${tags}" | sed 's/^/  /' >&2
  tag="$(grep -E "^${latest//./\\.}\." <<<"${tags}" | sort -V | tail -1)"
  row "${family}" minor stale "${pinned}" "" "${latest}" "" "${repo}:${tag}@$(crane digest "${repo}:${tag}")"
}

# go_watch [FINDINGS]: the builder's Go against tools.lock's, then fixes only a newer Go has.
go_watch() {
  local scan builder build fixes want
  read -r scan _ < <(sed -n 's/^GO=//p' "${root}/tools.lock")
  builder="$(pin HI_GO_BUILDER)"
  build="$(crane config "${builder}" | jq -r '.config.Env[]' | sed -n 's/^GOLANG_VERSION=//p')"
  echo "Go: the scans use ${scan}, the images build with ${build:-an unknown Go}"
  local drift=0
  if [ "${build}" != "${scan}" ]; then
    problem "HI_GO_BUILDER in images.lock builds with Go ${build:-unknown}, tools.lock scans with Go ${scan}: pin both to one Go"
    drift=1
  fi
  [ -n "${1:-}" ] || { go_row "${build}" "${scan}" "${drift}" ""; return 0; }
  # "<fixed> <osv> <repo>" for each finding a Go vulns.lock lets ci take fixes.
  fixes="$("${root}/hack/vuln-due.sh" "$1" |
    sed -nE 's/^([^:]+): fix available: ([^ ]+) in (stdlib|toolchain)@[^,]+, fixed in v?([^ ]+) .*$/\4 \2 \1/p' | sort -u)" ||
    { problem "Go: vuln-due.sh cannot date the scans' Go fixes"; go_row "${build}" "${scan}" "${drift}" ""; return 1; }
  [ -n "${fixes}" ] || { go_row "${build}" "${scan}" "${drift}" ""; return 0; }
  want="$(awk '{ print $1 }' <<<"${fixes}" | sort -V | tail -1)"
  problem "Go ${want} fixes vulnerabilities the scans reach: update GO in tools.lock and HI_GO_BUILDER in images.lock"
  awk '{ repos[$2 " (Go " $1 ")"] = repos[$2 " (Go " $1 ")"] " " $3 } END { for (k in repos) printf "  %s:%s\n", k, repos[k] }' <<<"${fixes}" | sort >&2
  go_row "${build}" "${scan}" 1 "${want}"
}

# go_row BUILD SCAN DRIFT WANT writes Go's row: the images' Go against the scans' and the Go a fix needs.
go_row() {
  local state=ok
  [ "$3" = 0 ] || state=stale
  row Go go "${state}" "${1:-unknown}" "" "${4:-$2}" "" "${4:+Go $4}"
}

if [ "${1:-}" = --check ]; then
  check
  echo "watch.lock covers images.lock"
  exit 0
fi
failed=0
check || failed=1
while read -r name policy note <&3; do
  case "${policy}" in
    follow) follow "${name}" "$(pin "${name}")" "${note}" || failed=1 ;;
    release) release "${name}" "$(pin "${name}")" "${note}" || failed=1 ;;
    minor) minor "${name}" "${note}" || failed=1 ;;
    none) echo "${name}: not watched: ${note}"; row "${name}" none unwatched "" "" "" "" "" ;;
  esac
done 3< <(entries)
if grep -qE '^HI_GO_BUILDER=' "${images}"; then
  go_watch "${1:-}" || failed=1
fi
exit "${failed}"
