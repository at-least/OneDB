# swift-sqlite

- The gate is `scripts/gate.sh`: run it before each commit. Built and gated on lab (x86_64).
- Sources/CSwiftSQLite/sqlite3.c, Sources/CSwiftSQLite/include/sqlite3.h, NOTICE's first section and
  Tests/SwiftSQLiteTests/Pinned.swift are written by `scripts/update-sqlite.sh` alone; never edit them by hand.
- No `unsafeFlags`: SwiftPM refuses them in a package taken by version.
- A new way for a caller to get the API wrong gets its refusal before it ships: a planted file in CompileTests when
  the compiler can refuse it (compiled with `-emit-sil`: a typecheck alone passes a transaction escaping into a Task),
  an error case whose words name the fix otherwise. Read swiftc's own words for the mistake first: where it says only
  "failed to produce diagnostic for expression", an `@available(*, unavailable, message:)` overload says the fix
  (SQL.swift has one).
- A test that holds a body with a latch runs under its suite's time limit, so a deadlock fails in a minute.

- SwiftSQLiteCheck reads sources by their syntax alone: a new way to write a statement (an interpolation label, a new
  method that takes `SQL`) is added to StatementCheck.swift and its fixture in the same change, or the check passes it
  over without a word.

## On macOS

The mini's session runs the same gate (arm64), and builds for iOS: `xcodebuild -scheme <scheme> -destination
'generic/platform=iOS' build`, with the scheme `xcodebuild -list` names.
