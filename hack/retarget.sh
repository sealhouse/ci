#!/usr/bin/env bash
# retarget.sh is sourced: it moves the files watch.lock names for a repo to images.lock's pins.
# failed is the caller's.
# shellcheck disable=SC2034

# targets NOTE prints the <repo>:<path> words a note starts with, as watch.sh reads them.
targets() {
  local w
  for w in $1; do
    [[ "${w}" =~ ^[a-z0-9-]+:[^[:space:]]+$ ]] || break
    echo "${w}"
  done
}

ere() { sed 's/[][\.*^$+?(){}|]/\\&/g' <<<"$1"; }

# retarget FILE REF TAGS moves FILE's pins of REF's repository, untagged or at a tag matching TAGS, to REF.
# It fails when FILE has none.
retarget() {
  local file="$1" ref="$2" tags="$3" name="${2%@*}" repo tag r
  repo="${name%:*}" tag="${name##*:}" r="$(ere "${name%:*}")"
  grep -qE "${r}(:(${tags}))?@sha256:[0-9a-f]{64}" "${file}" || return 1
  sed -E -i -e "s#${r}:(${tags})@sha256:[0-9a-f]{64}#${repo}:${tag}@${ref##*@}#g" \
    -e "s#${r}@sha256:[0-9a-f]{64}#${repo}@${ref##*@}#g" "${file}"
}

# retarget_repo REPO TREE LOCK WATCH moves the files of REPO's clone TREE that WATCH names to LOCK's pins, and
# sets moved to the pins that moved. A file it cannot move sets failed to 1.
retarget_repo() {
  local repo="$1" tree="$2" lock="$3" watch="$4" name policy note target path ref tags file files
  moved=()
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
        git -C "${tree}" diff --quiet -- "${file}" || moved+=("${name}")
      done <<<"${files}"
    done < <(targets "${note}")
  done < <(grep -vE '^(#|[[:space:]]*$)' "${watch}")
  [ "${#moved[@]}" -eq 0 ] || mapfile -t moved < <(printf '%s\n' "${moved[@]}" | sort -u)
}
