#!/usr/bin/env bash
# Refuses a vendored SQLite source whose bytes are not the ones scripts/update-sqlite.sh wrote: NOTICE holds each
# file's SHA-256.
#   scripts/vendored-check.sh
set -euo pipefail
cd "$(dirname "$0")/.."
status=0
for file in Sources/CSQLite/sqlite3.c Sources/CSQLite/include/sqlite3.h; do
  name=$(basename "$file")
  noted=$(sed -n "s/^  $name SHA-256 \([0-9a-f]*\)$/\1/p" NOTICE)
  got=$(openssl dgst -sha256 -r "$file" | cut -d ' ' -f 1)
  if [ "$got" != "$noted" ]; then
    echo "vendored-check: $file has SHA-256 $got, NOTICE says ${noted:-nothing}: the file is written by scripts/update-sqlite.sh alone, so restore it with \`git checkout $file\` or run that script"
    status=1
  fi
done
exit "$status"
