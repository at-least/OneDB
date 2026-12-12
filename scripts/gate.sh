#!/usr/bin/env bash
# Needs the network (the upstream step). The tree its last line names is the one a commit of the working files as they
# stand will have.
#   scripts/gate.sh
set -Eeuo pipefail
cd "$(dirname "$0")/.."
PATH=$HOME/.local/share/swiftly/bin:$PATH
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
began=$SECONDS

# the Xcode toolchain's swift-format on macOS, swift.org's on Linux
if command -v xcrun >/dev/null; then format=(xcrun swift-format); else format=(swift-format); fi

run() {
  local step=$1 bound=$2
  shift 2
  local start=$SECONDS status=0
  timeout --kill-after=10 "$bound" "$@" >"$logs/$step.log" 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    cat "$logs/$step.log"
    [ "$status" -eq 124 ] && echo "gate: $step ran past its bound of $bound"
    echo "gate: failed at $step"
    exit 1
  fi
  echo "$step: ok in $((SECONDS - start))s"
}

run format 2m "${format[@]}" lint --strict --parallel --recursive Package.swift Sources/OneDB \
  Sources/OneDBCrashChild Tests
run names 1m scripts/names-check.sh .
run boundary 1m bash -c '! grep -rnE "@testable|import CSQLite" Tests/OneDBAcceptanceTests Tests/TestSupport ||
  { echo "gate: a test that needs an internal is a unit test: move it to Tests/OneDBTests"; exit 1; }'
run manifest 1m bash -c '! grep -n "unsafeFlags" Package.swift |
  grep -vF ".unsafeFlags([\"-O2\"], .when(configuration: .debug))" ||
  { echo "gate: the one unsafeFlags in Package.swift is -O2 for debug, which SwiftPM and Xcode were seen to build in a package taken by version; no other was: state the setting another way"; exit 1; }'
run waits 1m bash -c '! grep -rnE --include="*.swift" "sleep|\.wait\(\)" Tests ||
  { echo "gate: a test forces its order and bounds its wait: use TestSupport (Latch, until, offPool, waited), which throws when patience runs out"; exit 1; }'
run build 15m swift build --build-tests
run test 5m bash -c 'out=$(swift test --skip-build 2>&1); status=$?; echo "$out"
  [ "$status" -eq 0 ] && grep -Eq "Test run with [1-9][0-9]* tests? .*passed" <<<"$out" &&
    ! grep -Eq "Test run with 0 tests" <<<"$out"'
grep -Eo "Test run with [0-9]+ tests? in [0-9]+ suites? passed" "$logs/test.log"
# the check's own test: a release OSV knows affected
run upstream 5m bash -c 'out=$(scripts/upstream-check.sh 3.43.0); status=$?; echo "$out"
  [ "$status" -eq 1 ] && grep -q "affecting this commit: .*CVE-2023-7104" <<<"$out"'
cp "$(git rev-parse --git-dir)/index" "$logs/index"
tree=$(GIT_INDEX_FILE=$logs/index git add -A && GIT_INDEX_FILE=$logs/index git write-tree)
echo "gate: ok in $((SECONDS - began))s, tree $tree on $(hostname -s)"
