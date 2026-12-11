# swift-sqlite

Agents write this project entirely, and it is fully optimized for agent vibe coding, debugging and RSI. This README is
the one file written for a human; every other file is written by an agent for agents.

[SQLite](https://sqlite.org) for Swift under a small synchronous API: one file, one writer connection and four readers
in WAL mode, owned by the package and never handed out.

**It carries SQLite whole** (NOTICE names the release): the amalgamation's `sqlite3.c` and `sqlite3.h`, untouched, built by SwiftPM with
the options `Package.swift` states. Nothing is needed from the system. NOTICE says where the two files came from and
their hashes.

## What it refuses, and when

The package is made so that a mistake is refused as early as it can be, by words that name the fix.

The compiler refuses:

- an `await` inside a write or a read (the body is synchronous), and so a write or a read nested in another;
- the transaction value leaving its body: captured by a `Task`, kept in a variable outside, or returned;
- a `String` given where SQL is asked: a statement is a `SQL` value, made from a string literal;
- a value of a type outside the closed set (Int64, Int, Double, Bool, String, Data, Date, SQLiteValue, an Optional of
  one, a list `[Int64]` or `[String]`) interpolated into SQL or read from a row: the set has no way in for a type of
  your own, which goes through its `rawValue`;
- `execute` or `insert` inside a read.

Each of these is a planted file in the tests that must not compile.

A value interpolated into a `SQL` literal becomes a parameter, never text, so no value can change what a statement
is. This holds for what is written by accident: `SQL(trusted:)` takes a `String` the program built itself, and is the
one place to look when asking where SQL could come from outside a literal.

At run time, before SQLite runs anything, a call is refused when it holds no statement or more than one, when it
would begin or end a transaction or change its connection (a `PRAGMA` that sets, `ATTACH`), when a read's statement
would write, when `execute` is given a statement that returns rows or `rows` one that returns none, and when a value
was interpolated where SQLite takes no parameter (inside quotes, or in a name's place). After the statement ran, a
call is refused when `row` finds a second row, when `insert` inserted no row (the write rolls back with the throw),
and when a column read does not hold the type asked for (the error names the column and the SQL).

## Use

```swift
.package(url: "git@github.com:newlix/swift-sqlite.git", exact: "0.1.0")   // product "SwiftSQLite"

import SwiftSQLite

let db = try SQLiteDatabase(path: "/srv/db/app.db")

let id = try await db.write { tx in
  try tx.insert("INSERT INTO \"stories\" (\"name\", \"made_at\") VALUES (\(name), \(Date()))")
}

let names: [String] = try await db.read { tx in
  try tx.rows("SELECT \"name\" FROM \"stories\" WHERE \"id\" IN (\(ids)) ORDER BY \"id\"").map { try $0["name"] }
}
```

- `write` is one `BEGIN IMMEDIATE … COMMIT`, rolled back when the body throws. Writes run one at a time, in the order
  called. Inside it: `execute` (returns the rows its statement changed), `insert` (returns the rowid its statement
  inserted), `rows`, `row`.
- `read` is one snapshot, taken when the body starts. Reads run side by side. Inside it: `rows`, `row`.
- A caller cancelled before its body starts gets `CancellationError` and the body never runs. A body that has
  started runs to its end, and its transaction commits or rolls back as it would have.
- Every connection has a thread of its own, so a slow query never holds one of Swift's cooperative threads.
- A list interpolated for `IN (\(ids))` is one parameter whatever its length. Its values are compared as they are:
  give a TEXT column a `[String]` and an INTEGER column an `[Int64]`.
- Every statement is prepared for its call; none is kept between calls. Two hundred thousand single-row INSERTs in
  one write took 1.6 to 1.9 times as long as with a statement kept prepared; a hundred rows per INSERT took the same.
- A `Date` is stored as the text `YYYY-MM-DD HH:MM:SS.SSS` in UTC, to the millisecond: it sorts as text and reads
  plainly in the `sqlite3` program.
- Fixed, not options: WAL, foreign keys enforced, every commit synced (`synchronous = FULL`), a ten-second wait for
  another connection's lock before `SQLiteError.busy`. A body cannot change them; it sets only
  `PRAGMA user_version` and `PRAGMA defer_foreign_keys`.
- Not here, on purpose: a migrator (keep the schema's version in `PRAGMA user_version`, written inside the write that
  makes the change), a query builder, record mapping, observation, savepoints, custom SQL functions, `ATTACH`,
  in-memory databases.

The file is an ordinary SQLite file: the `sqlite3` program and other libraries read it while it is open here.

## Check every statement against your schema

The product `SwiftSQLiteCheck` gives what Rust's sqlx and Go's sqlc give at build time, as one test of your own: it
reads your Swift sources, takes every SQL literal given to `execute`, `insert`, `rows` or `row` on a transaction, or
to a function of yours that takes `SQL`, and has SQLite prepare it against a database your own migrator just made,
running none of them.

```swift
// in a test target that depends on the product "SwiftSQLiteCheck"
@Test func everyStatementPreparesAgainstTheSchema() async throws {
  let path = try await freshlyMigratedDatabase()          // your migrator, a file of the test's own
  let report = try await checkSQLStatements(
    inSwiftSourcesUnder: [storeSourcesFolder], againstDatabaseAt: path)
  #expect(report.findings.isEmpty, "\(report)")
  #expect(report.unchecked.isEmpty, "\(report)")         // or the count you accept
}
```

A finding names the file, the line and the column, and says what SQLite said: a syntax error, a table or column the
schema lacks, a double-quoted string, two statements in one call, a value interpolated inside quotes, `execute` given
a statement that returns rows. It reaches statements no test runs.

What it cannot prepare from the text it lists instead, with the reason: a statement whose table name or whose part
is known only when the program runs. A part held in a `let … : SQL`, or returned by a function made of one literal,
is followed. It reads syntax alone, so a call counts when its receiver is plainly a transaction: the parameter of a
`write` or `read` body, or a parameter typed `SQLiteReadTx` or `SQLiteWriteTx`. It does not compare a column's type with the Swift type read from it: that is refused when the row is
read. Only this product needs swift-syntax; `SwiftSQLite` depends on nothing.

## Update SQLite

`scripts/update-sqlite.sh` takes the release sqlite.org's download page offers, checks the zip's SHA3-256 against the
one the page prints, and rewrites the two source files, NOTICE and the version the tests pin. Then run
`scripts/gate.sh`: the tests say what the new release changed (its version, its compile options).

`scripts/upstream-check.sh` says whether a newer SQLite is out and which vulnerabilities OSV knows for the release
carried.

## License

SQLite is in the public domain, and so are this package's own files (NOTICE).
