#!/usr/bin/env bash
# Vendors the SQLite release sqlite.org's download page offers (the newest: the page lists no other) into
# Sources/CSwiftSQLite: the amalgamation's sqlite3.c and sqlite3.h, untouched. The zip's SHA3-256 must equal the one the
# page prints beside it; its sha256 is recorded too. Written here: the sources, NOTICE's SQLite section (version, release
# date from changes.html, the zip's URL, size and both hashes, the day it was taken) and the version and source id the
# tests pin (Tests/SwiftSQLiteTests/Pinned.swift). Needs curl, unzip, openssl (3.x, for sha3-256).
#   scripts/update-sqlite.sh
# Then run the gate: `PRAGMA compile_options` and the version tests say what the new release changed.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/swift-sqlite-update.XXXXXX")
trap 'rm -rf "$work"' EXIT

curl -sS -m 60 -o "$work/download.html" https://sqlite.org/download.html
# PRODUCT,<version>,<year>/sqlite-amalgamation-<n>.zip,<size>,<sha3-256>
line=$(grep -E '^PRODUCT,[0-9.]+,[0-9]{4}/sqlite-amalgamation-[0-9]+\.zip,' "$work/download.html" || true)
[ -n "$line" ] && [ "$(printf '%s\n' "$line" | wc -l)" -eq 1 ] || { echo "the download page lists no one amalgamation" >&2; exit 1; }
IFS=, read -r _ version path size sha3 <<<"$line"
url=https://sqlite.org/$path
mkdir "$work/zip"
curl -sS -m 300 -o "$work/zip/amalgamation.zip" "$url"
got3=$(openssl dgst -sha3-256 -r "$work/zip/amalgamation.zip" | cut -d ' ' -f 1)
[ "$got3" = "$sha3" ] || { echo "$url: SHA3-256 $got3, the page says $sha3" >&2; exit 1; }
[ "$(wc -c <"$work/zip/amalgamation.zip" | tr -d ' ')" = "$size" ] || { echo "$url: not $size bytes" >&2; exit 1; }
sha256=$(openssl dgst -sha256 -r "$work/zip/amalgamation.zip" | cut -d ' ' -f 1)
mkdir "$work/unzipped"
unzip -q "$work/zip/amalgamation.zip" -d "$work/unzipped"
from=$work/unzipped/$(basename "$path" .zip)
header_version=$(sed -n 's/^#define SQLITE_VERSION  *"\(.*\)"$/\1/p' "$from/sqlite3.h")
[ "$header_version" = "$version" ] || { echo "the zip's sqlite3.h is $header_version, not $version" >&2; exit 1; }
source_id=$(sed -n 's/^#define SQLITE_SOURCE_ID  *"\(.*\)"$/\1/p' "$from/sqlite3.h")
released=$(curl -sS -m 60 https://sqlite.org/changes.html |
  sed -n "s|.*<h3>\([0-9-]*\) (${version//./\\.})</h3>.*|\1|p" | head -n 1)
[ -n "$released" ] || { echo "changes.html names no release date for $version" >&2; exit 1; }

c=$root/Sources/CSwiftSQLite
cp "$from/sqlite3.c" "$c/sqlite3.c"
cp "$from/sqlite3.h" "$c/include/sqlite3.h"

cat >"$root/Tests/SwiftSQLiteTests/Pinned.swift" <<EOF
// Written by scripts/update-sqlite.sh: the SQLite release vendored, as its sqlite3.h names it.
let pinnedVersion = "$version"
let pinnedSourceID =
  "$source_id"
EOF

# NOTICE: the SQLite section is rewritten, the rest kept
notice=$root/NOTICE
{
  echo "swift-sqlite carries SQLite $version (https://sqlite.org), released $released, source id"
  echo "$source_id."
  echo "Sources/CSwiftSQLite/sqlite3.c and Sources/CSwiftSQLite/include/sqlite3.h are the amalgamation's, untouched:"
  echo "  $url ($size bytes)"
  echo "  SHA3-256 $sha3 (as sqlite.org's download page prints it)"
  echo "  SHA-256  $sha256"
  echo "  taken $(date -u +%Y-%m-%d) by scripts/update-sqlite.sh"
  echo
  sed -n '/^SQLite is in the public domain/,$p' "$notice" 2>/dev/null || true
} >"$work/NOTICE"
grep -q '^SQLite is in the public domain' "$work/NOTICE" || { echo "NOTICE lost its license section" >&2; exit 1; }
mv "$work/NOTICE" "$notice"
echo "vendored SQLite $version ($released), SHA3-256 $sha3"
