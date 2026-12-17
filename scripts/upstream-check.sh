#!/usr/bin/env bash
# Says whether sqlite.org offers a newer SQLite than the release x.y.z, and which vulnerabilities OSV (osv.dev) knows
# for it; with no x.y.z, for the release vendored, which Tests/OneSQLiteTests/Pinned.swift names. It changes no file.
#   scripts/upstream-check.sh [x.y.z]
# OSV is asked by the commit of the tag version-<x.y.z> in SQLite's git mirror: SQLite's CVE records carry affected
# commit ranges. Exit 2 when a source (sqlite.org, the mirror, OSV) gave no answer it could read, whatever the others
# said; else 1 when a newer release is out or a vulnerability is known; else 0.
set -euo pipefail
folder=$(dirname "$0")
cd "$folder/.." || exit 2
mirror=https://github.com/sqlite/sqlite

subject=${1:+checked}
subject=${subject:-vendored}
version=${1:-$(sed -n 's/^let pinnedVersion = "\(.*\)"$/\1/p' Tests/OneSQLiteTests/Pinned.swift)}
newest=$(curl -sS --fail -m 60 https://sqlite.org/download.html |
  sed -n 's/^PRODUCT,\([0-9.]*\),[0-9]*\/sqlite-amalgamation-[0-9]*\.zip,.*/\1/p' | head -n 1) || newest=
mirror_seconds=120
commit=$(timeout "$mirror_seconds" git ls-remote --tags --refs "$mirror" "version-$version" | cut -f 1) || commit=
known="?"
if [[ -n $commit ]]; then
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

shown_commit=${commit:0:12}
echo "SQLite: $subject $version (mirror commit ${shown_commit:-unknown}); newest release ${newest:-unknown}"
failed=0
found=0
[[ -n $newest ]] || {
  echo "  could not read the newest release from https://sqlite.org/download.html: with an error of curl's above it" \
    "did not answer, so run this again later; with none its PRODUCT lines changed, so mend how this script reads them"
  failed=1
}
[[ -n $commit ]] || {
  echo "  could not find the tag version-$version in $mirror: with an error of git's above, or after $mirror_seconds s, it did" \
    "not answer, so run this again later; otherwise it has no such tag, so give a release of SQLite's as x.y.z"
  failed=1
}
[[ $known != "?" ]] || {
  if [[ -n $commit ]]; then
    echo "  could not read what OSV knows: with an error of curl's above https://api.osv.dev did not answer, so run" \
      "this again later; with python3's alone its answer has another form, so mend how this script reads it"
  else
    echo "  did not ask OSV, which is asked by the commit of the tag not found"
  fi
  failed=1
}
if [[ -n $newest ]] && [[ $newest != "$version" ]]; then
  echo "  newer upstream: $newest"
  found=1
fi
if [[ -n $known ]] && [[ $known != "?" ]]; then
  echo "  OSV knows, affecting this commit: $known"
  found=1
fi
[[ -n $known ]] || echo "  OSV knows none affecting this commit"
[[ $failed -eq 0 ]] || exit 2
exit "$found"
