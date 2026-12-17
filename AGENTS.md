# OneSQLite

- The gate is `gate test`, OneGate's command, on the package Gate/: before each stage's commit it runs every check and
  the test steps whose `reads` hold a change. `gate test --all`, every step on Linux and macOS, runs on GitHub's machines
  at each push to main (.github/workflows/gate.yml, OneGate's workflow) and notes the commit's pass; a tag waits for
  `gate passed origin/main` to say so for both. It needs the network. Built and gated on lab (x86_64).
- NOTICE's first section and Tests/OneSQLiteTests/Pinned.swift are written by `scripts/update-sqlite.sh` alone; never
  edit them by hand: of NOTICE the gate reads only the SHA-256 lines, and a wrong Pinned.swift fails VersionTests with no
  word of the script.
- A new way for a caller to get the API wrong gets its refusal before it ships: a planted file in CompileTests when
  the compiler can refuse it (compiled with `-emit-sil`: a typecheck alone passes a transaction escaping into a Task),
  an error case whose words name the fix otherwise. Read swiftc's own words for the mistake first: where it says only
  "failed to produce diagnostic for expression", an `@available(*, unavailable, message:)` overload says the fix
  (SQL.swift has one).
- A test that goes in and out through the public API alone is an acceptance test, in Tests/OneSQLiteAcceptanceTests,
  never in Tests/OneSQLiteTests, which no check refuses. Tests/TestSupport holds the helpers both share.

## On macOS

The mini's checkout is /Volumes/projects/OneSQLite: `ask-mini OneSQLite "<message>"` reaches its session. It runs
the same gate (arm64) and builds for iOS:
`xcodebuild -scheme OneSQLite -destination 'generic/platform=iOS' build`.
