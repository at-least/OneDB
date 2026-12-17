#!/usr/bin/env bash
# Vendors SQLite's newest release, the one sqlite.org's download page lists: writes its sources, NOTICE's first section
# and Tests/OneSQLiteTests/Pinned.swift, once the zip is the one the page describes. Takes no argument.
# Needs curl, unzip and openssl 3.x (for sha3-256).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/OneSQLite-update.XXXXXX")
trap 'rm -rf "$work"' EXIT

echo "reading the newest release from https://sqlite.org/download.html"
curl -sS --fail -m 60 -o "$work/download.html" https://sqlite.org/download.html
# PRODUCT,<version>,<year>/sqlite-amalgamation-<n>.zip,<size>,<sha3-256>
line=$(grep -E '^PRODUCT,[0-9.]+,[0-9]{4}/sqlite-amalgamation-[0-9]+\.zip,' "$work/download.html" || true)
listed=$(grep -c . <<<"$line" || true)
[[ $listed -eq 1 ]] || {
  printf 'https://sqlite.org/download.html lists %s amalgamations, where one is wanted:\n%s\n' "$listed" "$line" >&2
  echo "no file was changed: look at the PRODUCT lines in that page's source and mend how this script reads them" >&2
  exit 1
}
IFS=, read -r _ version path size sha3 <<<"$line"
url=https://sqlite.org/$path
mkdir "$work/zip"
echo "downloading $url, $size bytes"
curl -sS --fail -m 300 -o "$work/zip/amalgamation.zip" "$url"
got3=$(openssl dgst -sha3-256 -r "$work/zip/amalgamation.zip" | cut -d ' ' -f 1)
[[ $got3 == "$sha3" ]] || {
  echo "$url: SHA3-256 $got3, https://sqlite.org/download.html says $sha3; no file was changed: run this again," \
    "and if it says the same, do not take the zip: it is not the one sqlite.org describes" >&2
  exit 1
}
got_size=$(wc -c <"$work/zip/amalgamation.zip" | tr -d ' ')
[[ $got_size == "$size" ]] || {
  echo "$url: $got_size bytes, https://sqlite.org/download.html says $size; no file was changed: run this again," \
    "and if it says the same, look at the PRODUCT line in that page's source, whose form may have changed" >&2
  exit 1
}
sha256=$(openssl dgst -sha256 -r "$work/zip/amalgamation.zip" | cut -d ' ' -f 1)
mkdir "$work/unzipped"
unzip -q "$work/zip/amalgamation.zip" -d "$work/unzipped"
from=$work/unzipped/$(basename "$path" .zip)
header_version=$(sed -n 's/^#define SQLITE_VERSION  *"\(.*\)"$/\1/p' "$from/sqlite3.h")
[[ $header_version == "$version" ]] || {
  echo "sqlite3.h in $url has SQLITE_VERSION \"$header_version\", https://sqlite.org/download.html says $version; no" \
    "file was changed: the fix cannot be known from here; look at both" >&2
  exit 1
}
source_id=$(sed -n 's/^#define SQLITE_SOURCE_ID  *"\(.*\)"$/\1/p' "$from/sqlite3.h")
released=$(curl -sS --fail -m 60 https://sqlite.org/changes.html |
  sed -n "s|.*<h3>\([0-9-]*\) (${version//./\\.})</h3>.*|\1|p" | head -n 1)
[[ -n $released ]] || {
  echo "https://sqlite.org/changes.html has no heading <h3><date> ($version)</h3>; no file was changed: look at that" \
    "page: run this again once it names $version, or mend how this script reads its headings" >&2
  exit 1
}

# before any file is written, so that a run that fails here leaves the checkout as it was
notice=$root/NOTICE
grep -q '^SQLite is in the public domain' "$notice" || {
  echo "NOTICE has no line that starts 'SQLite is in the public domain', from which its license section is kept; no" \
    "file was changed: restore it with git checkout HEAD -- NOTICE and run this again" >&2
  exit 1
}

pinned=$root/Tests/OneSQLiteTests/Pinned.swift
had=$([[ ! -e $pinned ]] || sed -n 's/^let pinnedVersion = "\(.*\)"$/\1/p' "$pinned")
c=$root/Sources/CSQLite
cp "$from/sqlite3.c" "$c/sqlite3.c"
cp "$from/sqlite3.h" "$c/include/sqlite3.h"
cp "$from/shell.c" "$root/Sources/sqlite3/shell.c"

cat >"$pinned" <<EOF
// Written by scripts/update-sqlite.sh: the SQLite release vendored, as its sqlite3.h names it.
let pinnedVersion = "$version"
let pinnedSourceID =
  "$source_id"
EOF

sha256_c=$(openssl dgst -sha256 -r "$c/sqlite3.c" | cut -d ' ' -f 1)
sha256_h=$(openssl dgst -sha256 -r "$c/include/sqlite3.h" | cut -d ' ' -f 1)
sha256_shell=$(openssl dgst -sha256 -r "$root/Sources/sqlite3/shell.c" | cut -d ' ' -f 1)
today=$(date -u +%Y-%m-%d)
{
  echo "OneSQLite carries SQLite $version (https://sqlite.org), released $released, source id"
  echo "$source_id."
  echo "Sources/CSQLite/sqlite3.c, Sources/CSQLite/include/sqlite3.h and Sources/sqlite3/shell.c are the"
  echo "amalgamation's, untouched:"
  echo "  $url ($size bytes)"
  echo "  SHA3-256 $sha3 (as sqlite.org's download page prints it)"
  echo "  SHA-256  $sha256"
  echo "  sqlite3.c SHA-256 $sha256_c"
  echo "  sqlite3.h SHA-256 $sha256_h"
  echo "  shell.c SHA-256 $sha256_shell"
  echo "  taken $today by scripts/update-sqlite.sh"
  echo
  sed -n '/^SQLite is in the public domain/,$p' "$notice"
} >"$work/NOTICE"
mv "$work/NOTICE" "$notice"
if [[ $had == "$version" ]]; then
  echo "SQLite $version ($released), SHA3-256 $sha3, was vendored already: its files are written again, in ${SECONDS} s:" \
    "run gate test where git status shows a change"
else
  echo "vendored SQLite $version ($released), SHA3-256 $sha3, where ${had:-no release} was, in ${SECONDS} s:" \
    "run gate test, whose tests say what it changed"
fi
