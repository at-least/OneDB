#!/usr/bin/env bash
# swift-sqlite's gate: swift-format's lint with the repository's .swift-format, no two of the package's names equal but
# for case (scripts/names-check.sh), no `@testable` or `import CSQLite` in the acceptance tests or their support, the
# build of every target with every warning an error (Package.swift's settings), the tests of both targets (a run that
# ran none fails), and the test of scripts/upstream-check.sh: for SQLite 3.43.0 it lists CVE-2023-7104 (needs the
# network). Each step one line with its seconds, under a wall-clock bound; a failing step prints its output and the
# gate stops there. The last line says what passed: the tree gated (the one a commit of the working files as they
# stand will have) and the machine, and each test run's own line says how many ran (one run for each test target on
# Linux).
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

run format 2m "${format[@]}" lint --strict --parallel --recursive Package.swift Sources/SQLite \
  Sources/SQLiteCrashChild Tests
run names 1m scripts/names-check.sh .
run boundary 1m bash -c '! grep -rnE "@testable|import CSQLite" Tests/SQLiteAcceptanceTests Tests/TestSupport ||
  { echo "gate: a test that needs an internal is a unit test: move it to Tests/SQLiteTests"; exit 1; }'
run build 15m swift build --build-tests
run test 5m bash -c 'out=$(swift test --skip-build 2>&1); status=$?; echo "$out"
  [ "$status" -eq 0 ] && grep -Eq "Test run with [1-9][0-9]* tests? .*passed" <<<"$out" &&
    ! grep -Eq "Test run with 0 tests" <<<"$out"'
grep -Eo "Test run with [0-9]+ tests? in [0-9]+ suites? passed" "$logs/test.log"
# scripts/upstream-check.sh on SQLite 3.43.0 says it is affected by CVE-2023-7104, and exits 1
run upstream 5m bash -c 'out=$(scripts/upstream-check.sh 3.43.0); status=$?; echo "$out"
  [ "$status" -eq 1 ] && grep -q "affecting this commit: .*CVE-2023-7104" <<<"$out"'
cp "$(git rev-parse --git-dir)/index" "$logs/index"
tree=$(GIT_INDEX_FILE=$logs/index git add -A && GIT_INDEX_FILE=$logs/index git write-tree)
echo "gate: ok in $((SECONDS - began))s, tree $tree on $(hostname -s)"
