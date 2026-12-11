#!/usr/bin/env bash
# Refuses two names of the package at <folder> equal when lowercased: its targets' and products' names (Package.swift's
# `name:` strings) and the libraries it links (module maps' `link "…"`, Package.swift's `.linkedLibrary("…"`). On macOS's case-insensitive file system a
# target `Webp` would build libWebp.a among the -L folders, which `-lwebp` would then find instead of a system's libwebp.
#   scripts/names-check.sh [folder]
set -euo pipefail
folder=${1:-.}
names=$( {
  grep -o 'name: "[^"]*"' "$folder/Package.swift" | sed 's/name: "\(.*\)"/\1/'
  grep -o 'linkedLibrary("[^"]*"' "$folder/Package.swift" | sed 's/linkedLibrary("\(.*\)"/\1/' || true
  find "$folder/Sources" -name module.modulemap -exec grep -ho 'link "[^"]*"' {} + | sed 's/link "\(.*\)"/\1/' || true
} | sort -u)
clash=$(printf '%s\n' "$names" | awk '{ low = tolower($0); if (low in seen) print seen[low] " and " $0; else seen[low] = $0 }')
if [ -n "$clash" ]; then
  printf 'names-check: %s differ only by case: rename the target or product\n' "$clash"
  exit 1
fi
