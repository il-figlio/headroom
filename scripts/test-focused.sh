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
#
# Two ways to build, same tests and same filter:
#   direct   The default. Calls the selected toolchain's swiftc once per module
#            and runs the result with the toolchain's own Swift Testing runner
#            (swiftpm-testing-helper, the program `swift test` itself launches).
#            Skips SwiftPM's planning, which is most of a warm run.
#   swiftpm  `swift test`, as before. Used when HEADROOM_FOCUSED_SWIFTPM=1, and
#            automatically whenever the direct path can't vouch for its inputs:
#            the manifest changed, a tool or the SDK is missing, or the
#            environment overrides the toolchain.
# The direct path mirrors Modules/HeadroomUpdates/Package.swift by hand (two
# targets, macOS 13, Swift 5 mode, debug with testing enabled). It is pinned to
# that manifest's checksum below: change the manifest and this script falls back
# to swiftpm until the flags here are brought in step and the checksum updated.
set -eu
setopt pipefail
cd "${0:A:h:h}/Modules/HeadroomUpdates"
if (( $# > 1 )) || [[ "${1:-}" == -* || ( $# -eq 1 && -z "${1:-}" ) ]]; then
  print -u2 "usage: ${0:t} [test-name-regex]"; exit 64
fi
scratch=.build-headroom-focused
manifest_sha256=401d49c3dbfb69e25f030a4df2e24f312ef7da7bba200ea5611162e141f8131a
log="$(mktemp -t headroom-focused)"
trap 'rm -f "$log"' EXIT

# Both runners print Swift Testing's summary line. Neither fails on its own when
# a filter matches nothing, so no summary with at least one test is a failure.
require_tests_ran() {
  if ! grep -Eq 'Test run with [1-9][0-9]* tests? ' "$log"; then
    print -u2 "No tests ran${1:+ matching '$1'}."; exit 1
  fi
}

run_swiftpm() {
  local extra=()
  # Same plugin workaround as check.sh.
  local plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
  [[ -d "$plugins" ]] && extra=(-Xswiftc -plugin-path -Xswiftc "$plugins")
  (( $# )) && extra+=(--filter "$1")
  swift test --disable-xctest --scratch-path $scratch "${extra[@]}" 2>&1 | tee "$log"
  require_tests_ran "$@"
}

# Sets the toolchain variables and returns 0 only when every input of the direct
# path is present and unambiguous. Sets $why to the reason otherwise.
direct_inputs() {
  [[ -z "${HEADROOM_FOCUSED_SWIFTPM:-}" ]] || { why="HEADROOM_FOCUSED_SWIFTPM is set"; return 1 }
  # These redirect `swift test` to another compiler; let SwiftPM interpret them.
  local v; for v in TOOLCHAINS SWIFT_EXEC SWIFT_DRIVER_SWIFT_FRONTEND_EXEC; do
    [[ -z "${(P)v:-}" ]] || { why="$v is set"; return 1 }
  done
  local dev; dev="$(xcode-select -p 2>/dev/null)" || { why="no developer directory"; return 1 }
  local tc="$dev" platform="$dev/Library/Developer"          # Command Line Tools layout
  if [[ -d "$dev/Toolchains/XcodeDefault.xctoolchain" ]]; then # Xcode layout
    tc="$dev/Toolchains/XcodeDefault.xctoolchain" platform="$dev/Platforms/MacOSX.platform/Developer"
  fi
  swiftc="$tc/usr/bin/swiftc"
  helper="$tc/usr/libexec/swift/pm/swiftpm-testing-helper"
  plugins="$tc/usr/lib/swift/host/plugins/testing"
  frameworks="$platform/Library/Frameworks"
  testing_lib="$platform/usr/lib"
  sdk="${SDKROOT:-}"
  [[ -n "$sdk" ]] || sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" || { why="no macOS SDK"; return 1 }
  sdk="${sdk:A}"
  [[ -x "$swiftc" && -x "$helper" ]] || { why="swiftc or swiftpm-testing-helper missing from $tc"; return 1 }
  [[ -d "$plugins" && -d "$frameworks/Testing.framework" ]] || { why="Swift Testing missing from $dev"; return 1 }
  [[ -f "$sdk/SDKSettings.json" ]] || { why="SDK $sdk is incomplete"; return 1 }
  local sum; sum="$(/usr/bin/openssl dgst -sha256 -r Package.swift 2>/dev/null)" || { why="cannot checksum the manifest"; return 1 }
  [[ "${sum%% *}" == "$manifest_sha256" ]] || { why="Package.swift differs from the manifest this script mirrors"; return 1 }
  zmodload zsh/stat zsh/mapfile zsh/system 2>/dev/null || { why="zsh modules unavailable"; return 1 }
}

# Size and modification time (ns) of each file, for noticing a replaced tool or
# a damaged artifact. Fails if any file is missing.
identity() {
  local -a st; local f out=
  for f; do zstat -A st -F %s.%N +mtime -- "$f" 2>/dev/null || return 1
            out+="$f $st "; zstat -A st +size -- "$f"; out+="$st"$'\n'; done
  print -rn -- "$out"
}

# build <name> <key> <recipe> <outputs...> -- <sources...>
# Runs <recipe> <sources...> unless the stamp left by the last successful build
# holds exactly this key, these sources byte for byte, and these output files.
# The stamp is removed before compiling and written after, so an interrupted or
# failed build can never be mistaken for a finished one. Leaves what the stamp
# holds in $built for builds that depend on this one.
build() {
  local name=$1 key=$2 recipe=$3; shift 3
  local -a outputs; while [[ $1 != -- ]]; do outputs+=$1; shift; done; shift
  local f want="$key"$'\n'
  for f; do want+="== $f ${#mapfile[$f]}"$'\n'"${mapfile[$f]}"$'\n'; done
  local stamp=$direct/$name.stamp id
  if [[ -f $stamp ]] && id="$(identity $outputs)" && [[ "${mapfile[$stamp]}" == "$want$id" ]]; then
    built="$want$id"; return 0
  fi
  rm -f $stamp
  $recipe "$@"
  id="$(identity $outputs)"
  built="$want$id"
  print -rn -- "$built" > $stamp.tmp && mv -f $stamp.tmp $stamp
}

compile_library() {
  "$swiftc" $common -module-name HeadroomUpdates "$@" \
    -emit-module -emit-module-path $direct/HeadroomUpdates.swiftmodule -c -o $direct/HeadroomUpdates.o
}

# Compiling and linking are separate steps, as in SwiftPM: one swiftc call doing
# both with -g also runs dsymutil, which costs as much as the link itself.
compile_tests() {
  "$swiftc" $common -module-name HeadroomUpdatesChecks "$@" \
    -I $direct -F $frameworks -plugin-path $plugins -c -o $direct/HeadroomUpdatesChecks.o
  "$swiftc" -target $target -sdk $sdk -emit-library -o $bundle.tmp \
    $direct/HeadroomUpdatesChecks.o $direct/HeadroomUpdates.o -F $frameworks -L $testing_lib \
    -Xlinker -rpath -Xlinker $frameworks -Xlinker -rpath -Xlinker $testing_lib
  mv -f $bundle.tmp $bundle   # a run in progress keeps the bundle it loaded
}

run_direct() {
  local direct=$scratch/direct
  local bundle=${direct:A}/HeadroomUpdatesChecks.dylib
  mkdir -p $direct
  # One build at a time per checkout; a second run waits, then finds it current.
  local lock_fd; : >> $direct/lock; zsystem flock -f lock_fd $direct/lock
  local arch=$CPUTYPE; [[ $arch == aarch64 ]] && arch=arm64
  local target=$arch-apple-macosx13.0
  # Anything that changes what the compiler produces belongs in the key.
  local -a common=(-target $target -sdk $sdk -swift-version 5 -Onone -g
                   -enable-testing -parse-as-library -wmo -module-cache-path $direct/ModuleCache)
  local tools; tools="$(identity $swiftc $helper $sdk/SDKSettings.json $frameworks/Testing.framework $plugins)"
  local built key="direct 2"$'\n'"$tools"$'\n'"$common"

  local -a sources=(Sources/HeadroomUpdates/**/*.swift(N)) tests=(Tests/HeadroomUpdatesChecks/**/*.swift(N))
  (( $#sources && $#tests )) || { print -u2 "No Swift sources under $PWD."; exit 1 }
  build HeadroomUpdates "$key" compile_library $direct/HeadroomUpdates.{o,swiftmodule} -- $sources

  # swiftpm-testing-helper loads the bundle and calls its main. This is the
  # Swift Testing half of the entry point SwiftPM generates for a test target.
  local entry=$direct/entry/TestEntryPoint.swift
  local entry_source=$'import Testing\n@main struct HeadroomFocusedTestRunner {\n  static func main() async { await Testing.__swiftPMEntryPoint() as Never }\n}'
  if [[ ! -f $entry || "${mapfile[$entry]}" != "$entry_source"$'\n' ]]; then
    mkdir -p $entry:h; print -r -- "$entry_source" > $entry
  fi
  # The key is the library's whole stamp: its key, sources and built files.
  build HeadroomUpdatesChecks "$built" compile_tests $bundle -- $tests $entry
  zsystem flock -u $lock_fd

  local -a args=(--test-bundle-path $bundle $bundle --testing-library swift-testing)
  (( $# )) && args+=(--filter "$1")
  # The runner exits non-zero by itself for failures and for an empty selection.
  local run_status=0
  "$helper" $args 2>&1 | tee "$log" || run_status=$?
  require_tests_ran "$@"
  return $run_status
}

why=
if direct_inputs; then
  run_direct "$@"
else
  print -u2 "${0:t}: using swift test ($why)"
  run_swiftpm "$@"
fi
