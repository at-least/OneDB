# OneDB

- The gate is `make test`, which runs `gate test`, OneGate's command, on the package Gate/: before each stage's commit
  it runs every check and the test steps whose `reads` hold a change; `make test all=1` runs every step and records the
  tree's pass, before main moves to a stack of commits and before a tag. Built and gated on lab (x86_64).
- Sources/CSQLite/sqlite3.c, Sources/CSQLite/include/sqlite3.h, Sources/sqlite3/shell.c, NOTICE's first section
  and Tests/OneDBTests/Pinned.swift are written by `scripts/update-sqlite.sh` alone; never edit them by hand.
- A new way for a caller to get the API wrong gets its refusal before it ships: a planted file in CompileTests when
  the compiler can refuse it (compiled with `-emit-sil`: a typecheck alone passes a transaction escaping into a Task),
  an error case whose words name the fix otherwise. Read swiftc's own words for the mistake first: where it says only
  "failed to produce diagnostic for expression", an `@available(*, unavailable, message:)` overload says the fix
  (SQL.swift has one).
- A test that goes in and out through the public API alone is an acceptance test, in Tests/OneDBAcceptanceTests; one
  that needs an internal or SQLite's C API is a unit test, in Tests/OneDBTests. Tests/TestSupport holds the helpers
  both share.
- A test waits through Tests/TestSupport's helpers (`waitFor`, `until`, `offPool`, `Latch`), bounded by `patience`, which
  throw when it runs out: a thread blocked for good is ended by no time limit, and hangs the run.

## On macOS

The mini's checkout is /Volumes/projects/OneDB: `ask-mini OneDB "<message>"` reaches its session. It runs
the same gate, `make test all=1` (arm64), and builds for iOS:
`xcodebuild -scheme OneDB -destination 'generic/platform=iOS' build`.
