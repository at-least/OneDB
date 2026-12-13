#!/usr/bin/env bash
# Every target but those of C alone is built with the strict checks of Package.swift's `strict` and no other Swift
# setting: a later one can turn a check off again (.treatWarning("StrictMemorySafety", as: .warning)).
set -euo pipefail
cd "$(dirname "$0")/.."
swift package dump-package | python3 -I -c '
import json, sys
wanted = [
    {"treatAllWarnings": {"_0": "error"}}, {"enableUpcomingFeature": {"_0": "ExistentialAny"}},
    {"enableUpcomingFeature": {"_0": "MemberImportVisibility"}},
    {"enableUpcomingFeature": {"_0": "InternalImportsByDefault"}}, {"strictMemorySafety": {}}]
failed = False
for target in json.load(sys.stdin)["targets"]:
    if target["name"] in {"CSQLite", "sqlite3"}: continue
    given = [s for s in target["settings"] if s["tool"] == "swift"]
    if [s["kind"] for s in given] != wanted or any("condition" in s for s in given):
        print("settings-check: target " + target["name"] + " is built with " + json.dumps(given)
            + ": give it swiftSettings: strict, with nothing beside it and its five checks whole")
        failed = True
sys.exit(failed)'
