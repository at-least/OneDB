# OneSQLite

Agents write this project entirely, and it is fully optimized for agent vibe coding and debugging. This README is
the one file written for a human; every other file is written by an agent for agents.

[SQLite](https://sqlite.org) for Swift under a small synchronous API: one file, one writer connection and four readers
in WAL mode, owned by the package and never handed out. It carries its own SQLite and needs nothing from the system.
It runs on macOS 15, iOS 26 and later, and on Linux.

## Use

```swift
.package(url: "git@github.com:at-least/OneSQLite.git", exact: "0.15.0")   // product "OneSQLite"

import OneSQLite

let db = try SQLiteDatabase(path: "/srv/db/app.db", file: .mustExist)

try await db.write { tx in
  try tx.execute("UPDATE \"stories\" SET \"name\" = \(name) WHERE \"id\" = \(id)")
}

let made: Int64 = try await db.write { tx in
  try tx.insert("INSERT INTO \"stories\" (\"name\", \"made_at\") VALUES (\(name), \(Date()))")
}

let names: [String] = try await db.read { tx in
  try tx.values("SELECT \"name\" FROM \"stories\" WHERE \"id\" IN (\(ids)) ORDER BY \"id\"")
}

let story: (name: String, made: Date)? = try await db.read { tx in
  try tx.row("SELECT \"name\", \"made_at\" FROM \"stories\" WHERE \"id\" = \(id)").map {
    (try $0["name"], try $0["made_at"])
  }
}
```

- An open says what is expected at the path, so a path written wrong is never taken for an empty database:
  `.mustExist` throws `SQLiteError.noFile` where no file is and refuses an empty one; `.mustBeNew` makes the file and
  throws `.fileExists` where anything is, also when another process made it a moment before; `.madeIfMissing` takes
  either. A new file has the permissions SQLite gives it, 0644 less the process's umask. The package deletes no file:
  one `.mustBeNew` made is left where the open then fails, empty, and where the caller's first write into it fails,
  which calls `close()` and removes the one file.
- `write` is one `BEGIN IMMEDIATE … COMMIT`, rolled back when the body throws. Writes run one at a time, in the order
  called. Inside it: `execute` (returns the count of rows its statement changed), `insert` (returns the id of the
  one row its INSERT made, read with a RETURNING of the rowid it adds; an INSERT that may insert none, by OR IGNORE, ON
  CONFLICT DO NOTHING or INSERT … SELECT, is run with `value` and a RETURNING of the id, `let id: Int64? = try
  tx.value("INSERT … ON CONFLICT DO NOTHING RETURNING \"id\"")`, which gives nil where no row was inserted), and
  everything a read has.
- `read` is one snapshot, taken when the body starts: a read whose body asks nothing still waits for a reader and
  opens a transaction on the file. A read and a write never wait for each other: a read called while a write is under
  way has the rows before it, so a screen that shows what was just written awaits the write first, or takes the rows
  the write's own body read and returned. Four reads run side by side, and a fifth waits for one of them. Inside it:
  `rows` and `row` (at most one row, a second refused), `values` and `value` for a statement of one column (`value` is
  nil for no row and for NULL, which `row` tells apart), and `prepare`, which checks a statement against the schema,
  runs nothing and returns the names of the result's columns: what a test that prepares every statement of a program
  calls, and how it holds that `execute` is given one that returns none and `value` and `values` one of a single column.
- The schema's version is kept in `PRAGMA user_version`, read and written inside the write that makes the change:
  there is no migrator.
- `db.vacuum()` rebuilds the file to the size its rows need, after a large deletion: SQLite runs VACUUM in no
  transaction, so no body can. It returns whether the file has that size already: false while a read under way still
  needs the log, and then a later write brings it. An error in that copy has the step `vacuumCheckpoint`: the rebuild
  was committed. The log file beside it (`-wal`) keeps the size of the largest write, the vacuum's
  included, until `await db.close()`.
- What a write cost, for a test that bounds it, is the difference of two counts taken before and after it:
  `db.pagesWritten()`, the pages written to the log since the file was opened, each `page_size` + 24 bytes there; and,
  inside a `write`, `SELECT total_changes()`, the rows changed, those of triggers and of a full-text index's own tables
  included (in a `read` it is 0: a reader changes none). Taken twice inside one `write`, the difference is the rows
  its INSERTs, UPDATEs and DELETEs touched in between, a row set to the value it had included; a change of the schema
  or of `user_version` counts none.
- `close()` returns once the file is no longer open here: the calls already made run first, a call after it throws
  `SQLiteError.closed`. A database never closed closes some time after its last reference goes. It is awaited, so a
  `deinit` cannot call it, and there is none that blocks: inside a body it would wait for its own thread for ever. A
  test opens, runs, closes and deletes the file in one async function that takes the test as a closure.
- Until `close()` a committed write may be in the log file (`-wal`) alone, so the database is the file and its log
  together: a copy of the file without its log lacks those writes, a new table included. After `close()` the
  file alone is the whole database and the log is gone. A program that ends without `close()` (a migration that
  runs and exits) leaves the log beside the file; nothing is lost, and the next open reads both.
- `writeWithoutForeignKeys` is a write for a migration that rebuilds a table others reference (create the new one,
  copy, DROP the old, RENAME): foreign keys are not enforced while its body runs, so the DROP deletes no child row.
  Every reference is checked before the commit, and a row left referring to nothing rolls it all back.
- `read(within: .seconds(10)) { tx in … }` is a read with a time limit, counted from the call. Past it a read still
  waiting for one of the four readers never runs its body; one that started has the statement SQLite is running
  stopped and every later one refused; the caller gets `SQLiteError.timedOut`, also where the body catches the error,
  and the reader serves the next read. Not stopped: the body's own Swift code (a body that asks SQLite for nothing
  more returns its value, however late), one long step inside SQLite (the sort of a large result), and the wait for
  another program's lock on the file while the read starts. A write has no limit.
- A caller cancelled before its body starts gets `CancellationError` and the body never runs. A body that has
  started runs to its end (a read's limit apart), and its transaction commits or rolls back as it would have.
  A write that must run even though its caller was cancelled (one that corrects a row after the cancel) is called inside
  `withTaskCancellationShield` (Linux, macOS 27, iOS 27) or, on an older system, in a task of its own:
  `try await Task { try await db.write { … } }.value`.
- Every connection has a thread of its own, so a slow statement never holds one of Swift's cooperative threads. The
  body runs on that thread, outside the caller's task: there a `@TaskLocal` has its default value and
  `Task.isCancelled` is false, with no error. Read either before the call, into a constant the body captures.
- A list interpolated for `IN (\(ids))` is one parameter whatever its length, the `json_each` and the JSON written
  for you. Its values are compared as they are: give a TEXT column a `[String]` and an INTEGER column an `[Int64]` or
  `[Int]`.
- A file SQLite cannot use is told by name on the failure that `cannotOpen` and `failed` carry: `isNotADatabase` (a
  file of another kind or an empty one, found by the open unless it was overwritten since) and `isCorrupt` (damaged,
  found by the first statement that meets it).
- Where SQLite takes no parameter: `\(identifier: name)` writes a table's or column's name, quoted;
  `\(literal: 3)` writes an integer (`PRAGMA user_version = \(literal: 3)`); `\(sql: part)` joins a part kept as a
  `SQL` value, its values with it. Written `\(part)`, a `String` is a value there as everywhere: `SELECT \(part)`
  gives back the part's own text, with no error.
- `EXPLAIN QUERY PLAN \(sql: statement)` through `rows` gives a statement's plan, of one that writes too and in a read
  too: it runs nothing. A list's parameter is a table there (`SCAN json_each`), whatever index serves the rest.
- A column is read into the type the place asks for, so the place states one: `let n: Int64 = try row["n"]`, or
  `try row["n"] as Int64`. One converted as it is read states it on the closure, with no cast:
  `try tx.values("SELECT …").map { (lang: String) in try Lang(lang) }`, and the same after `value`. So stated, `values`
  refuses a NULL; with no type there, a converter that takes an Optional is given nil for it.
- A statement stays prepared after its call and is found again by its text, up to 128 on each connection, the one
  used longest ago dropped first: a loop of one INSERT parses it once.
- A `Date` is stored as the text `YYYY-MM-DD HH:MM:SS.SSS` in UTC, to the millisecond: it sorts as text and reads
  plainly in the `sqlite3` program. A column read as a `Date` must hold that form: any other text, or a number, is
  refused.
- Full-text search is SQLite's FTS5: `CREATE VIRTUAL TABLE … USING fts5(…)`, kept by triggers, read with
  `WHERE "notes_fts" MATCH \(term)`, the term being FTS5's query syntax. Its index keeps a deleted row's words in the
  file until it is told not to, once, when it is made:
  `INSERT INTO "notes_fts" ("notes_fts", "rank") VALUES ('secure-delete', 1)`.
- Fixed, not options: WAL, foreign keys enforced, every commit synced (`synchronous = FULL`), a deleted row's
  bytes overwritten with zeros (`secure_delete`, a full-text index apart; the log file beside the database keeps
  earlier pages until `close()`), a bounded wait for another connection's lock before `SQLiteError.busy`, whose words say how long. A body
  cannot change them; it sets only `PRAGMA user_version`.
- Not here, on purpose: a migrator, a query builder, record mapping, savepoints, custom SQL functions, `ATTACH`,
  temporary tables, in-memory databases, and observation: a caller that shows data another call may change reads it
  again when it wants it fresh. `PRAGMA data_version` is no shortcut for that here: SQLite counts it for each
  connection apart, and two reads may run on two connections.

The file is an ordinary SQLite file: the `sqlite3` program and other libraries read it while it is open here.

## Ask a statement's plan

Which index a statement uses depends on the SQLite that runs it, its release and the options it was built with: the
system's `sqlite3` may show another plan than the program gets, and a plan seen under another library is to be looked at
again here. The package carries SQLite's own command-line program, built from the same files with the same options:

```
swift run -c release --package-path .build/checkouts/OneSQLite sqlite3 -readonly app.db "EXPLAIN QUERY PLAN SELECT …"
```

The path is the one SwiftPM checks the package out to, so the program is of the release the caller is pinned to. It is
built when first asked for, and is no part of a program that uses the package. Run it as the user the program runs as:
beside a file nobody has open it leaves a `-shm` and an empty `-wal`, which the next open must be allowed to write. A
test holds a plan through `rows`.

## What it refuses, and when

The package is made so that a mistake is refused as early as it can be, by words that name the fix.

The compiler refuses:

- an `await` inside a write or a read (the body is synchronous), and so a write or a read nested in another;
- the transaction value leaving its body: captured by a `Task`, kept in a variable outside, or returned;
- a `String` given where SQL is asked, as a statement or as a part joined with `\(sql:)`: a statement is a `SQL`
  value, made from a string literal (kept in a constant as `let q: SQL = "…"`);
- a value of a type outside the closed set (Int64, Int, Double, Bool, String, Data, Date, SQLiteValue, an Optional of
  one) interpolated into SQL or read from a row, a list `[Int64]`, `[Int]` or `[String]` being interpolated too: the set has
  no way in for a type of your own, which goes through its `rawValue`;
- `execute` or `insert` inside a read.

Each of these is a planted file in the tests that must not compile.

A value interpolated into a `SQL` literal becomes a parameter, never text, so no value can change what a statement
is. This holds for what is written by accident: `SQL(trusted:)` takes a `String` the program built itself, and is the
one place to look when asking where SQL could come from outside a literal.

At run time, before SQLite runs anything, a call is refused when

- it holds no statement, or more than one;
- it would begin or end a transaction, or change its connection (a `PRAGMA` that sets, `ATTACH`, a temporary table,
  view or trigger);
- a read's statement would write;
- `execute` is given a statement that returns rows, or `rows` one that can return none (no SELECT and no RETURNING: a
  `DELETE … RETURNING` that deletes nothing gives an empty list);
- a value was interpolated where SQLite takes no parameter (inside quotes, where a pattern is written `LIKE '%' ||
  \(term) || '%'` instead, or in a name's place), or as the whole first term of an `ORDER BY`, `GROUP BY` or
  `PARTITION BY`, where it would be a constant that orders nothing;
- `value` or `values` is given a statement of more than one column;
- the statement has a parameter written by hand (`?`, `?1`, `:name`): its parameters are the values interpolated and
  no others;
- `insert` is given an INSERT whose rowid SQLite does not give back, and the error's words name the way for each:
  into a WITHOUT ROWID table (a RETURNING of its key, read with `row`), a view (insert into the table it shows), a
  virtual table such as an FTS5 index (`execute`, then `SELECT last_insert_rowid()`), or a table with columns named
  `rowid`, `_rowid_` and `oid` (rename one);
- its text holds a NUL, an interpolated `Double` is NaN, or an interpolated `Date` lies outside the years 1601 to
  9999.

After the statement ran, a call is refused when

- `row`, `value` or `insert` finds a second row, or `insert` none;
- a table, view or trigger written `temp.name` turned out temporary (its write commits nothing);
- a column read is no column of the result or the name of several, or does not hold the type asked for (the error
  names the column and the SQL);
- a TEXT value is not UTF-8 (its bytes are read as `Data` through `CAST(… AS BLOB)`).

## Update SQLite

The package carries SQLite whole: the amalgamation's `sqlite3.c`, `sqlite3.h` and `shell.c`, untouched, built by SwiftPM
with the options `Package.swift` states, so nothing is needed from the system. NOTICE names the release, where the files
came from and their hashes.

`scripts/update-sqlite.sh` takes the release sqlite.org's download page offers, checks the zip's SHA3-256 against the
one the page prints, and rewrites the source files, NOTICE and the version the tests pin. Then run
`gate test`: the tests say what the new release changed (its version, its compile options).

`scripts/upstream-check.sh` says whether a newer SQLite is out and which vulnerabilities OSV knows for the release
carried.

## License

SQLite is in the public domain, and so are this package's own files (NOTICE).
