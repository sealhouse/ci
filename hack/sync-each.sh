#!/usr/bin/env bash
# sync-each.sh start|finish runs sync-fork.sh or sync-finish.sh for every fork in forks.lock,
# then lists the forks that failed with the errors each one printed.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
mode="$1"
case "${mode}" in
  start) script="${root}/hack/sync-fork.sh" ;;
  finish) script="${root}/hack/sync-finish.sh" ;;
  *) echo "usage: sync-each.sh start|finish" >&2; exit 2 ;;
esac

errs="$(mktemp -d)"
trap 'rm -rf "${errs}"' EXIT
failed=()
while read -r fork upstream branch; do
  echo "::group::${fork}"
  # Show the script's stderr as it runs and keep a copy for the summary.
  { "${script}" "${fork}" "${upstream}" "${branch}" 2>&1 1>&3 3>&- | tee "${errs}/${fork}" >&2 3>&-; } 3>&1
  rc="${PIPESTATUS[0]}"
  echo "::endgroup::"
  [ "${rc}" -eq 0 ] || failed+=("${fork}")
done < <(grep -v '^#' "${root}/forks.lock")

[ "${#failed[@]}" -gt 0 ] || { echo "${mode}: every fork succeeded"; exit 0; }

# Push progress and git hints go to stderr too, so they are left out of the summary.
reason() { grep -v -E '^(remote:|hint:)|^\s*$' "${errs}/$1" | tail -n 20; }
echo
echo "${mode}: ${#failed[@]} fork(s) failed: ${failed[*]}"
for fork in "${failed[@]}"; do
  msg="$(reason "${fork}")"
  [ -n "${msg}" ] || msg="exited non-zero without an error message"
  echo "-- ${fork}"
  while IFS= read -r line; do echo "   ${line}"; done <<<"${msg}"
  # An annotation is one line, so its newlines are encoded.
  enc="${msg//'%'/%25}"
  enc="${enc//$'\r'/%0D}"
  echo "::error title=${mode} failed for ${fork}::${enc//$'\n'/%0A}"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    fence='```'
    printf '### %s failed for %s\n\n%s\n%s\n%s\n\n' "${mode}" "${fork}" "${fence}" "${msg}" "${fence}" >>"${GITHUB_STEP_SUMMARY}"
  fi
done
exit 1
