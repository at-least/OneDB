# swift-sqlite

- The gate is `scripts/gate.sh`: run it before each commit. Built and gated on lab (x86_64).
- Sources/CSQLite/sqlite3.c, Sources/CSQLite/include/sqlite3.h, NOTICE's first section and
  Tests/SQLiteTests/Pinned.swift are written by `scripts/update-sqlite.sh` alone; never edit them by hand.
- No `unsafeFlags`: SwiftPM refuses them in a package taken by version.
- A new way for a caller to get the API wrong gets its refusal before it ships: a planted file in CompileTests when
  the compiler can refuse it (compiled with `-emit-sil`: a typecheck alone passes a transaction escaping into a Task),
  an error case whose words name the fix otherwise. Read swiftc's own words for the mistake first: where it says only
  "failed to produce diagnostic for expression", an `@available(*, unavailable, message:)` overload says the fix
  (SQL.swift has one).
- A test that goes in and out through the public API alone is an acceptance test, in Tests/SQLiteAcceptanceTests:
  its files `import SQLite`, so the compiler refuses an internal, and the gate's `boundary` step refuses `@testable`
  and `import CSQLite` there and in Tests/TestSupport (the helpers both targets share). A test that needs an internal
  or SQLite's C API is a unit test, in Tests/SQLiteTests.
- A test's wait is bounded (Tests/TestSupport/Support.swift's `patience`) and throws when it runs out: a thread
  blocked for good is ended by no time limit, and hangs the run.

## On macOS

The mini's checkout is /Volumes/projects/swift-sqlite: `ask-mini swift-sqlite "<message>"` reaches its session. It runs
the same gate (arm64), and builds for iOS: `xcodebuild -scheme SQLite -destination 'generic/platform=iOS' build`.
