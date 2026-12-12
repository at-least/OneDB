#!/usr/bin/env bash
# Says whether a SQLite newer than the one vendored (or than x.y.z) is out, and which vulnerabilities OSV knows for
# it. OSV is asked by the commit of the tag version-<x.y.z> in SQLite's git mirror, whose affected ranges SQLite's
# CVE records carry; nothing is sent but that public commit. Exit 0 when nothing is newer and none is known, 1
# otherwise, 2 when a source could not be asked.
#   scripts/upstream-check.sh [x.y.z]
set -uo pipefail
cd "$(dirname "$0")/.."
mirror=https://github.com/sqlite/sqlite

subject=${1:+checked}
subject=${subject:-vendored}
version=${1:-$(sed -n 's/^let pinnedVersion = "\(.*\)"$/\1/p' Tests/OneDBTests/Pinned.swift)}
newest=$(curl -sS -m 60 https://sqlite.org/download.html |
  sed -n 's/^PRODUCT,\([0-9.]*\),[0-9]*\/sqlite-amalgamation-[0-9]*\.zip,.*/\1/p' | head -n 1)
commit=$(timeout 120 git ls-remote --tags --refs "$mirror" "version-$version" | cut -f 1)
known="?"
if [ -n "$commit" ]; then
  answer=$(curl -sS --fail -m 60 -X POST https://api.osv.dev/v1/query -H 'Content-Type: application/json' \
    -d "{\"commit\": \"$commit\"}") || answer=
  known=$(printf '%s' "$answer" |
    python3 -I -c 'import json, sys
answer = json.load(sys.stdin)
# OSV answers {} for none known; anything else (an error, a further page not asked for) is not "none"
assert isinstance(answer, dict) and set(answer) <= {"vulns"}, answer
print(" ".join(v["id"] for v in answer.get("vulns", [])))') ||
    known="?"
fi

echo "SQLite: $subject $version (mirror commit ${commit:0:12}); newest release ${newest:-unknown}"
failed=0
found=0
[ -n "$newest" ] || { echo "  could not ask sqlite.org"; failed=1; }
[ -n "$commit" ] || { echo "  could not find the tag version-$version in $mirror"; failed=1; }
[ "$known" != "?" ] || { echo "  could not ask OSV"; failed=1; }
if [ -n "$newest" ] && [ "$newest" != "$version" ]; then
  echo "  newer upstream: $newest"
  found=1
fi
if [ -n "$known" ] && [ "$known" != "?" ]; then
  echo "  OSV knows, affecting this commit: $known"
  found=1
fi
[ "$known" != "" ] || echo "  OSV knows none affecting this commit"
[ "$failed" -eq 0 ] || exit 2
exit "$found"
