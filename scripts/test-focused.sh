#!/bin/zsh
# Fast development loop for Modules/HeadroomUpdates (release ordering and update
# policy). Builds only that package: no app, HeadroomCore or Sparkle. Artifacts
# persist in the package's .build-headroom-focused/, so later runs are incremental.
#
#   ./scripts/test-focused.sh                # every test in the package
#   ./scripts/test-focused.sh ReleaseTests   # tests matching one regex
#
# Covers changes under Modules/HeadroomUpdates/ and the GITHUB_REPO and FEED_URL
# values in packaging/app.env. Anything else needs check.sh. Not a gate: run
# verify.sh before pushing, which runs these tests too.
set -eu
setopt pipefail
cd "${0:A:h:h}/Modules/HeadroomUpdates"
if (( $# > 1 )) || [[ "${1:-}" == -* || ( $# -eq 1 && -z "${1:-}" ) ]]; then
  print -u2 "usage: ${0:t} [test-name-regex]"; exit 64
fi
extra=()
# Same plugin workaround as check.sh.
plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
[[ -d "$plugins" ]] && extra=(-Xswiftc -plugin-path -Xswiftc "$plugins")
(( $# )) && extra+=(--filter "$1")
log="$(mktemp -t headroom-focused)"
trap 'rm -f "$log"' EXIT
swift test --disable-xctest --scratch-path .build-headroom-focused "${extra[@]}" 2>&1 | tee "$log"
# swift test exits 0 when a filter matches nothing.
if ! grep -Eq 'Test run with [1-9][0-9]* tests? ' "$log"; then
  print -u2 "No tests ran${1:+ matching '$1'}."; exit 1
fi
