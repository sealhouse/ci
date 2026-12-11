#!/usr/bin/env bash
# go-cache.sh writes the step outputs for the Go cache: enabled, path, key and restore-keys.
# The key moves with the toolchain and the go.sum files; each run saves under its own id, and a restore takes the
# newest entry with the same go.sum files, else the newest for the toolchain. Local lanes share the host's caches.
set -euo pipefail

if [ -n "${SEALHOUSE_CI:-}" ]; then
  echo enabled=false
  exit 0
fi
prefix="go-$(go env GOOS)-$(go env GOARCH)-$(go env GOVERSION)"
sums="$(git ls-files -z -- '*go.sum' | sort -z | xargs -0 -r sha256sum | sha256sum | cut -c1-16)"
echo enabled=true
echo "key=${prefix}-${sums}-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
printf 'path<<EOF\n%s\n%s\n%s\nEOF\n' "$(go env GOCACHE)" "$(go env GOMODCACHE)" \
  "${GOLANGCI_LINT_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/golangci-lint}"
printf 'restore-keys<<EOF\n%s\n%s\nEOF\n' "${prefix}-${sums}-" "${prefix}-"
