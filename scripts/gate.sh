#!/usr/bin/env bash
# Needs the network. The tree its last line names is the one a commit of the working files as they stand will have.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
PATH=$HOME/.local/share/swiftly/bin:$PATH
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
began=$SECONDS
failed=()

if command -v xcrun >/dev/null; then format=(xcrun swift-format); else format=(swift-format); fi

# a step that fails is returned as failed, its output printed
step() {
  local step=$1 bound=$2
  shift 2
  local start=$SECONDS status=0
  timeout --kill-after=10 "$bound" "$@" >"$logs/$step.log" 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    cat "$logs/$step.log"
    # 124: ended at its bound; 137: killed ten seconds after it
    case $status in 124 | 137) echo "gate: $step ran past its bound of $bound" ;; esac
    echo "gate: failed at $step (status $status)"
    return 1
  fi
  echo "$step: ok in $((SECONDS - start))s"
}

# format, build and the rule checks end the gate at once: what follows needs them
run() { step "$@" || exit 1; }

# every test step runs to its end, so that one run shows every failure
try() { step "$@" || failed+=("$1"); }

run format 2m "${format[@]}" lint --strict --parallel --recursive Package.swift Sources/OneDB \
  Sources/OneDBCrashChild Tests
run names 1m scripts/names-check.sh .
run boundary 1m bash -c '! grep -rnE "@testable|import CSQLite" Tests/OneDBAcceptanceTests Tests/TestSupport ||
  { echo "gate: a test that needs an internal is a unit test: move it to Tests/OneDBTests"; exit 1; }'
run manifest 1m bash -c '! grep -n "unsafeFlags" Package.swift |
  grep -vF ".unsafeFlags([\"-O2\"], .when(configuration: .debug))" ||
  { echo "gate: the one unsafeFlags in Package.swift is -O2 for debug, which SwiftPM and Xcode were seen to build in a package taken by version; no other was: state the setting another way"; exit 1; }'
run settings 2m scripts/settings-check.sh
run vendored 1m scripts/vendored-check.sh
run waits 1m bash -c '! grep -rnE --include="*.swift" "sleep|\.wait\(\)|waitUntilExit" Tests ||
  { echo "gate: a test forces its order and bounds its wait: use TestSupport (Latch, until, offPool, waitFor), each of which throws when patience runs out; a Process is waited for through its terminationHandler"; exit 1; }'
run build 15m swift build --build-tests
# not captured in a variable: a run ended at its bound leaves what it printed, the test that hung included
try test 5m swift test --skip-build
if [ ${#failed[@]} -gt 0 ]; then
  : # its output is printed above
elif ! grep -Eq "Test run with [1-9][0-9]* tests? .*passed" "$logs/test.log" ||
  grep -Eq "Test run with 0 tests" "$logs/test.log"; then
  cat "$logs/test.log"
  echo "gate: failed at test: a test target ran no test"
  failed+=(test)
else
  grep -Eo "Test run with [0-9]+ tests? in [0-9]+ suites? passed" "$logs/test.log"
fi
# the check's own test: a release OSV knows affected
try upstream 5m bash -c 'scripts/upstream-check.sh 3.43.0 | tee "$0"; status=${PIPESTATUS[0]}
  echo "upstream-check exit $status (wanted 1, with CVE-2023-7104 among what OSV knows)"
  [ "$status" -eq 1 ] && grep -q "affecting this commit: .*CVE-2023-7104" "$0"' "$logs/upstream.out"
# said, never judged: a release newer than the one carried would fail every change, whatever it touched
scripts/upstream-check.sh | sed 's/^/upstream: /' || true
if [ ${#failed[@]} -gt 0 ]; then
  echo "gate: failed at ${failed[*]} in $((SECONDS - began))s on $(hostname -s)"
  exit 1
fi
cp "$(git rev-parse --git-dir)/index" "$logs/index"
tree=$(GIT_INDEX_FILE=$logs/index git add -A && GIT_INDEX_FILE=$logs/index git write-tree)
echo "gate: ok in $((SECONDS - began))s, tree $tree on $(hostname -s)"
