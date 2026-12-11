// What a body may say, and what is refused before SQLite runs it.
import Foundation
import Testing

@testable import SwiftSQLite

@Suite(.timeLimit(.minutes(1))) struct StatementTests {
  /// SQLite's own prepare runs the first of two statements and says nothing of the second.
  @Test func aSecondStatementInOneCallIsRefusedAndNothingRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1); INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.severalStatements(sql: sql.text)) {
        try await db.write { tx in try tx.execute(sql) }
      }
      #expect(try await count(db) == 0)
      // a trailing semicolon, blanks and comments are no statement
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3); -- done\n /* c */ ;  ")
      }
      #expect(try await count(db) == 1)
    }
  }

  @Test(arguments: ["COMMIT", "BEGIN", "ROLLBACK", "SAVEPOINT s", "RELEASE s", "END"])
  func aBodyMayNotControlTheTransaction(_ control: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.transactionControl(sql: control)) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try tx.execute(SQL(trusted: control))
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        }
      }
      #expect(try await count(db) == 0, "the write's first row was rolled back with it")
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await count(db) == 1)
    }
  }

  @Test func aParameterWrittenByHandIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let two: SQL = "INSERT INTO \"t\" (\"x\") VALUES (? + \(1))"
      await #expect(throws: SQLiteError.handParameter(sql: two.text)) {
        try await db.write { tx in try tx.execute(two) }
      }
      for named: SQL in [
        "INSERT INTO \"t\" (\"x\") VALUES (\(1) + ?7)",
        "INSERT INTO \"t\" (\"x\") VALUES (\(1) + :x)",
        "INSERT INTO \"t\" (\"x\") VALUES (?)", "INSERT INTO \"t\" (\"x\") VALUES (\(1) + ?)",
        "INSERT INTO \"t\" (\"x\") VALUES (\(1) + ?1)",
        "INSERT INTO \"t\" (\"x\") VALUES (\(1) + :value1)",
        "INSERT INTO \"t\" (\"x\") VALUES (:value1 + \(1))",
        // a value close after a keyword, and its number beside it
        "INSERT INTO \"t\" (\"x\") SELECT NOT\(1) + ?1",
        "INSERT INTO \"t\" (\"x\") SELECT 1 LIMIT\(1) OFFSET ?1",
        "INSERT INTO \"t\" (\"x\") VALUES (\(1) + \(2) + ?2)",
      ] {
        await #expect(throws: SQLiteError.handParameter(sql: named.text)) {
          try await db.write { tx in try tx.execute(named) }
        }
      }
      // a ? by hand does not take the place of a value lost inside quotes, though the count is the same
      let term = "a"
      let both: SQL = "SELECT \"x\" FROM \"t\" WHERE 'a' LIKE '%\(term)%' OR \"x\" = ?"
      await #expect(throws: SQLiteError.valueNotAParameter(sql: both.text, valueNumber: 1)) {
        _ = try await db.read { tx in try tx.rows(both) }
      }
      let named: SQL = "SELECT \"x\" FROM \"t\" WHERE 'a' LIKE '%\(term)%' OR \"x\" = :x"
      await #expect(throws: SQLiteError.handParameter(sql: named.text)) {
        _ = try await db.read { tx in try tx.rows(named) }
      }
      #expect(try await count(db) == 0)
      // a value inside a quoted name that happens to exist, and its own name by hand beside it
      let part = ":value1"
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"q\" (\"c:value1\" INTEGER) STRICT")
      }
      let inAName: SQL = "SELECT \"c\(part)\" AS \"x\", :value1 AS \"y\" FROM \"q\""
      await #expect(throws: SQLiteError.handParameter(sql: inAName.text)) {
        _ = try await db.read { tx in try tx.rows(inAName) }
      }
      // a value's name inside a quoted string or a comment is text, and a ? there too: neither is a parameter
      let texts: [String] = try await db.read { tx in
        let row = try #require(
          try tx.row(
            """
            SELECT ':value1' AS "a", '?1 ?' AS "b", \(term) AS "c" -- :value1 is the term, ?1 too
            """))
        return [try row["a"], try row["b"], try row["c"]]
      }
      #expect(texts == [":value1", "?1 ?", "a"])
    }
  }

  /// A statement whose run failed is kept like any other, and its next run starts clean.
  @Test func aKeptStatementThatFailedRunsAgain() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let keys: [Int64] = try await db.write { tx in
        try tx.execute("CREATE TABLE \"keys\" (\"k\" INTEGER PRIMARY KEY) STRICT")
        func add(_ k: Int64) throws -> Int {
          try tx.execute("INSERT INTO \"keys\" (\"k\") VALUES (\(k))")
        }
        #expect(try add(1) == 1)
        #expect(throws: SQLiteError.self) { try add(1) }
        #expect(try add(2) == 1)
        return try tx.rows("SELECT \"k\" FROM \"keys\" ORDER BY \"k\"").map { try $0["k"] }
      }
      #expect(keys == [1, 2])
    }
  }

  @Test(arguments: [
    ("INSERT INTO \"ruled\" (\"n\", \"u\") VALUES (NULL, 1)", 1299),
    ("INSERT INTO \"ruled\" (\"n\", \"u\") VALUES (1, 7)", 2067),
    ("INSERT INTO \"ruled\" (\"n\", \"u\") VALUES (-1, 2)", 275),
    ("INSERT INTO \"ruled\" (\"n\", \"u\") VALUES ('word', 3)", 3091),
  ])
  func aBrokenRuleIsAConstraintWithItsOwnCode(_ sql: String, _ code: Int32) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"ruled\" (\"n\" INTEGER NOT NULL CHECK (\"n\" >= 0), \"u\" INTEGER UNIQUE) STRICT"
        )
        try tx.execute("INSERT INTO \"ruled\" (\"n\", \"u\") VALUES (0, 7)")
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(SQL(trusted: sql)) }
      }
      guard case .constraint(let failure) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(failure.extendedCode == code)
      #expect(failure.sql == sql)
    }
  }

  /// One spelling for a column: the name as the statement gives it. No second way to read `Name` as `name`.
  @Test func aColumnIsReadByItsNameInItsExactCase() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT 1 AS \"Name\""
      let wanted = SQLiteError.noSuchColumn(column: "name", sql: sql.text, columns: ["Name"])
      await #expect(throws: wanted) {
        _ = try await db.read { tx in try tx.row(sql)?["name"] as Int64? }
      }
    }
  }

  @Test func aValueInATriggersOrAViewsBodyIsRefusedWithItsFix() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let n = 5
      for sql: SQL in [
        "CREATE TRIGGER \"g\" AFTER INSERT ON \"t\" BEGIN DELETE FROM \"t\" WHERE \"x\" = \(n); END",
        "CREATE VIEW \"v\" AS SELECT \"x\" FROM \"t\" WHERE \"x\" = \(n)",
      ] {
        let refused = await #expect(throws: SQLiteError.self) {
          try await db.write { tx in try tx.execute(sql) }
        }
        #expect(refused?.description.contains("write an integer there as \\(literal:)") == true)
      }
    }
  }

  @Test func aValueInsideQuotesOrInANamesPlaceIsRefusedWithItsFix() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let term = "a"
      let table = "t"
      let quoted: SQL = "SELECT \"x\" FROM \"t\" WHERE \"x\" LIKE '%\(term)%'"
      let inQuotes = await #expect(throws: SQLiteError.self) {
        _ = try await db.read { tx in try tx.rows(quoted) }
      }
      #expect(inQuotes == .valueNotAParameter(sql: quoted.text, valueNumber: 1))
      #expect(inQuotes?.description.contains("LIKE '%' || \\(value) || '%'") == true)
      let asName = await #expect(throws: SQLiteError.self) {
        _ = try await db.read { tx in try tx.rows("SELECT \"x\" FROM \(table)") }
      }
      #expect(asName?.description.contains("name as \\(identifier:)") == true)
      #expect(asName?.localizedDescription == asName?.description)
    }
  }

  @Test(arguments: [
    "PRAGMA query_only = ON", "PRAGMA foreign_keys = OFF", "PRAGMA journal_mode = DELETE",
    "PRAGMA locking_mode = EXCLUSIVE", "PRAGMA busy_timeout = 0", "PRAGMA wal_checkpoint(TRUNCATE)",
    "PRAGMA temp.user_version = 4",
    "ATTACH DATABASE 'other.db' AS \"other\"", "CREATE TEMP TABLE \"mine\" (\"x\" INTEGER)",
    "CREATE TEMP VIEW \"mine\" AS SELECT 1 AS \"x\"",
    "CREATE TEMP TRIGGER \"mine\" AFTER INSERT ON \"t\" BEGIN DELETE FROM \"t\"; END",
    "DETACH DATABASE \"main\"",
  ])
  func aBodyCannotChangeItsConnection(_ setting: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      @Sendable func settings(_ tx: SQLiteReadTx) throws -> [String] {
        // a reader cannot ask its journal mode: SQLite counts that PRAGMA as one that writes
        let names = ["foreign_keys", "query_only", "locking_mode", "busy_timeout"]
        return try (tx is SQLiteWriteTx ? names + ["journal_mode"] : names).map {
          let row = try tx.row(SQL(trusted: "PRAGMA \($0)"))
          let name = $0 == "busy_timeout" ? "timeout" : $0
          return "\($0) \(try row?[name] as SQLiteValue? ?? .null)"
        }
      }
      let writerBefore = try await db.write { tx in try settings(tx) }
      let readerBefore = try await db.read { tx in try settings(tx) }
      // each way a statement reaches SQLite's parser: the two calls, in a write and in a read, and behind another
      await #expect(throws: SQLiteError.connectionSetting(sql: setting)) {
        try await db.write { tx in try tx.execute(SQL(trusted: setting)) }
      }
      await #expect(throws: SQLiteError.connectionSetting(sql: setting)) {
        _ = try await db.write { tx in try tx.rows(SQL(trusted: setting)) }
      }
      await #expect(throws: SQLiteError.connectionSetting(sql: setting)) {
        _ = try await db.read { tx in try tx.rows(SQL(trusted: setting)) }
      }
      let behind = "SELECT 1 AS \"x\"; " + setting
      await #expect(throws: SQLiteError.severalStatements(sql: behind)) {
        _ = try await db.read { tx in try tx.rows(SQL(trusted: behind)) }
      }
      #expect(try await db.write { tx in try settings(tx) } == writerBefore)
      #expect(try await db.read { tx in try settings(tx) } == readerBefore)
      // nothing of a refused call's second statement acted, not even what a body may set
      let deferred: Int64? = try await db.write { tx in
        _ = try? tx.rows("SELECT 1 AS \"x\"; PRAGMA defer_foreign_keys = ON")
        return try tx.row("PRAGMA defer_foreign_keys")?["defer_foreign_keys"]
      }
      #expect(deferred == 0)
    }
  }

  /// What a body reads or does through a PRAGMA with an argument, each spelled as SQLite takes it.
  @Test(arguments: [
    "PRAGMA user_version = 3", "PRAGMA defer_foreign_keys = ON", "PRAGMA table_info(\"t\")",
    "PRAGMA table_xinfo(\"t\")", "PRAGMA table_list(\"t\")", "PRAGMA index_list(\"t\")",
    "PRAGMA index_info(\"i\")", "PRAGMA index_xinfo(\"i\")", "PRAGMA foreign_key_list(\"t\")",
    "PRAGMA foreign_key_check(\"t\")", "PRAGMA integrity_check(1)", "PRAGMA quick_check(1)",
    "PRAGMA optimize(2)", "PRAGMA incremental_vacuum(1)", "PRAGMA TABLE_INFO(\"t\")",
    "PRAGMA temp.table_info(\"t\")", "PRAGMA main.user_version = 3",
  ])
  func aPragmaThatChangesNoConnectionIsAllowed(_ pragma: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE INDEX \"i\" ON \"t\" (\"x\")")
        do throws(SQLiteError) {
          _ = try tx.rows(SQL(trusted: pragma))
        } catch .wrongCall {
          try tx.execute(SQL(trusted: pragma))
        }
      }
    }
  }

  @Test func aStatementThatCannotRunInATransactionSaysSo() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        _ = try await db.write { tx in try tx.rows("PRAGMA wal_checkpoint") }
      }
      #expect(
        refused?.description.contains("cannot run inside a transaction, which every body is")
          == true,
        "\(String(describing: refused))")
    }
  }

  @Test func textHoldingANULIsRefusedNotCut() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let cut = "INSERT INTO \"t\" (\"x\") VALUES (1)\u{0}; INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.nulInSQL(sql: cut)) {
        try await db.write { tx in try tx.execute(SQL(trusted: cut)) }
      }
      #expect(try await count(db) == 0)
    }
  }

  @Test func executeIsForStatementsWithoutRowsAndRowsForThoseWith() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.wrongCall(sql: "SELECT 1 AS \"x\"", returnsRows: true)) {
        try await db.write { tx in try tx.execute("SELECT 1 AS \"x\"") }
      }
      let insert: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1)"
      await #expect(throws: SQLiteError.wrongCall(sql: insert.text, returnsRows: false)) {
        try await db.write { tx in _ = try tx.rows(insert) }
      }
      #expect(try await count(db) == 0)
      // RETURNING gives an INSERT rows
      let id: Int64 = try await db.write { tx in
        try #require(
          try tx.row("INSERT INTO \"t\" (\"x\") VALUES (5) RETURNING \"rowid\" AS \"id\""))["id"]
      }
      #expect(id == 1)
    }
  }

  @Test func aCallWithNoStatementIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      for sql in ["", "  ", "-- nothing here"] as [SQL] {
        await #expect(throws: SQLiteError.noStatement(sql: sql.text)) {
          try await db.write { tx in try tx.execute(sql) }
        }
      }
    }
  }

  /// The count is the statement's own: SQLite's keeps an earlier statement's after one that changes no row by itself.
  @Test func executeReturnsTheRowsItsStatementChanged() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let counts: [Int] = try await db.write { tx in
        try tx.execute("CREATE TABLE \"log\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"logged\" AFTER INSERT ON \"t\" BEGIN INSERT INTO \"log\" (\"x\") VALUES (NEW.\"x\"); END"
        )
        return [
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)"),
          try tx.execute("CREATE TABLE \"other\" (\"x\" INTEGER) STRICT"),
          try tx.execute("UPDATE \"t\" SET \"x\" = \"x\" + 10 WHERE \"x\" > 1"),
          try tx.execute("UPDATE \"t\" SET \"x\" = 0 WHERE \"x\" = 99"),
          try tx.execute("PRAGMA user_version = 7"),
          try tx.execute("DELETE FROM \"t\""),
        ]
      }
      #expect(counts == [3, 0, 2, 0, 0, 3])
    }
  }

  /// The id of an inserted row is what RETURNING gives of that statement: its own row, each of several, none when it
  /// inserted none, and a key that is no rowid.
  @Test func anInsertedRowsIdIsReadWithRETURNING() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      @Sendable func insertingUnlessNamed(_ name: String) -> SQL {
        """
        INSERT INTO "named" ("name") SELECT \(name) WHERE NOT EXISTS (SELECT 1 FROM "named" WHERE "name" = \(name))
        RETURNING "id"
        """
      }
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"named\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT NOT NULL UNIQUE, \"n\" INTEGER NOT NULL DEFAULT 0) STRICT"
        )
        try tx.execute("CREATE TABLE \"log\" (\"id\" INTEGER PRIMARY KEY, \"x\" TEXT) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"logged\" AFTER INSERT ON \"named\" BEGIN INSERT INTO \"log\" (\"id\", \"x\") VALUES (NEW.\"id\" + 100, NEW.\"name\"); END"
        )
        try tx.execute(
          "CREATE TABLE \"coded\" (\"code\" TEXT PRIMARY KEY, \"n\" INTEGER NOT NULL) STRICT, WITHOUT ROWID"
        )
        let one: Int64? = try tx.row(
          "INSERT INTO \"named\" (\"name\") VALUES (\("a")) RETURNING \"id\"")?[
            "id"]
        #expect(one == 1, "the statement's own row, not its trigger's")
        let several: [Int64] = try tx.rows(
          "INSERT INTO \"named\" (\"name\") VALUES (\("b")), (\("c")) RETURNING \"id\""
        ).map { try $0["id"] }
        #expect(several == [2, 3])
        let none: Int64? = try tx.row(
          "INSERT OR IGNORE INTO \"named\" (\"name\") VALUES ('a') RETURNING \"id\"")?["id"]
        #expect(none == nil)
        #expect(try tx.row(insertingUnlessNamed("a"))?["id"] as Int64? == nil)
        #expect(try tx.row(insertingUnlessNamed("e"))?["id"] as Int64? == 4)
        let code: String? = try tx.row(
          "INSERT INTO \"coded\" (\"code\", \"n\") VALUES ('zh', 1) RETURNING \"code\"")?["code"]
        #expect(code == "zh")
      }
    }
  }

  /// A schema's version kept in the file's header is written and read in a write, and undone with it.
  @Test func userVersionIsWrittenInAWriteAndRolledBackWithIt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let steps: Int64 = 3
      try await db.write { tx in try tx.execute("PRAGMA user_version = \(literal: steps)") }
      await #expect(throws: CancellationError.self) {
        try await db.write { tx in
          try tx.execute("PRAGMA user_version = 4")
          throw CancellationError()
        }
      }
      let version: Int64? = try await db.read { tx in
        try tx.row("PRAGMA user_version")?["user_version"]
      }
      #expect(version == 3)
    }
  }

  /// What a gate check of every statement against the schema rests on: EXPLAIN prepares a statement, resolving its
  /// tables and columns, and runs none of it. In a write: SQLite counts the EXPLAIN of a statement that writes as one.
  @Test func explainPreparesAStatementAgainstTheSchemaAndRunsNothing() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let plan = try await db.write { tx in
        try tx.rows(SQL(trusted: "EXPLAIN INSERT INTO \"t\" (\"x\") VALUES (NULL)"))
      }
      #expect(!plan.isEmpty)
      #expect(try await count(db) == 0)
      do {
        _ = try await db.write { tx in
          try tx.rows(SQL(trusted: "EXPLAIN SELECT \"missing\" FROM \"t\" WHERE \"x\" = NULL"))
        }
        Issue.record("a column the schema lacks was prepared")
      } catch SQLiteError.failed(let failure) {
        #expect(
          failure.message
            == "no such column: \"missing\" - should this be a string literal in single-quotes?")
      }
    }
  }

  @Test func aReadMayNotWrite() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1) RETURNING \"x\""
      await #expect(throws: SQLiteError.writeInRead(sql: sql.text)) {
        _ = try await db.read { tx in try tx.rows(sql) }
      }
      // a write that returns no rows is told it writes, not to call execute, which a read lacks
      let delete: SQL = "DELETE FROM \"t\""
      await #expect(throws: SQLiteError.writeInRead(sql: delete.text)) {
        _ = try await db.read { tx in try tx.rows(delete) }
      }
      #expect(try await count(db) == 0)
    }
  }

  @Test func rowRefusesASecondRow() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)") }
      let sql: SQL = "SELECT \"x\" FROM \"t\""
      await #expect(throws: SQLiteError.severalRows(sql: sql.text)) {
        _ = try await db.read { tx in try tx.row(sql) }
      }
      #expect(
        try await db.read { tx in try tx.row("SELECT \"x\" FROM \"t\" WHERE \"x\" = 3") } == nil)
      let first: Int64? = try await db.read { tx in
        try tx.row("SELECT \"x\" FROM \"t\" ORDER BY \"x\" DESC LIMIT 1")?["x"]
      }
      #expect(first == 2)
    }
  }

  @Test func aConstraintAndABusyLockAreTheirOwnErrors() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"u\" (\"k\" TEXT PRIMARY KEY, \"t\" INTEGER REFERENCES \"u2\"(\"id\")) STRICT"
        )
        try tx.execute("CREATE TABLE \"u2\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute("INSERT INTO \"u\" (\"k\") VALUES ('a')")
      }
      do {
        try await db.write { tx in try tx.execute("INSERT INTO \"u\" (\"k\") VALUES ('a')") }
        Issue.record("a duplicate key was written")
      } catch SQLiteError.constraint(let failure) {
        #expect(failure.extendedCode == 1555)  // SQLITE_CONSTRAINT_PRIMARYKEY
        #expect(failure.sql == "INSERT INTO \"u\" (\"k\") VALUES ('a')")
      }
      do {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"u\" (\"k\", \"t\") VALUES ('b', 9)")
        }
        Issue.record("a dangling reference was written")
      } catch SQLiteError.constraint(let failure) {
        #expect(failure.extendedCode == 787)  // SQLITE_CONSTRAINT_FOREIGNKEY
      }
      // another database on the file holds the write lock past this one's busy timeout
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, readers: 1, busyTimeout: .milliseconds(50))
      let latch = Latch()
      let holder = Task { try await db.write { _ in try latch.hold() } }
      try await latch.waitEntered()
      do {
        try await other.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
        Issue.record("wrote while another connection held the lock")
      } catch SQLiteError.busy(let failure) {
        #expect(failure.code == 5)
        #expect(failure.sql == "BEGIN IMMEDIATE")
        // in the caller's words: it wrote a write, never BEGIN IMMEDIATE
        let words = SQLiteError.busy(failure).description
        #expect(words.hasPrefix("the write could not start"))
        #expect(!words.contains("BEGIN IMMEDIATE"))
      }
      latch.release()
      try await holder.value
    }
  }

  /// A path beginning `file:` names a file by that name in the working folder: its query is not read.
  @Test func aFileNameIsAPathNeverAURI() async throws {
    let name = "file:swift-sqlite-test-\(UUID().uuidString).db?mode=ro"
    let literal = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: name).path
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: literal + suffix)
      }
    }
    let db = try SQLiteDatabase(path: name)
    try await db.write { tx in try tx.execute("CREATE TABLE \"a\" (\"b\" INTEGER) STRICT") }
    #expect(
      FileManager.default.fileExists(atPath: literal),
      "written as the file named so, mode=ro not read")
    for path in [":memory:", ""] {
      let refused = #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path) }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record("\(String(describing: refused))")
        continue
      }
      #expect(failure.message == "the path names no file: give the path of a file on disk")
      #expect(refused?.description.hasSuffix(failure.message) == true)
    }
  }

  @Test func aKeptStatementRunsAgainFromItsStartWithItsNewValues() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      @Sendable func over(_ least: Int64) -> SQL {
        "SELECT \"x\" FROM \"t\" WHERE \"x\" >= \(least) ORDER BY \"x\""
      }
      let seen = try await db.write { tx in
        for x in [1, 2, 3] as [Int64] { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
        // left after its first row: the next run of the same text starts over
        #expect(throws: SQLiteError.severalRows(sql: over(0).text)) { _ = try tx.row(over(1)) }
        return try [over(1), over(3), over(2)].map { sql in
          try tx.rows(sql).map { try $0["x"] as Int64 }
        }
      }
      #expect(seen == [[1, 2, 3], [3], [2, 3]])
    }
  }

  @Test func aKeptStatementHasTheColumnsOfTheSchemaAsItIsNow() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      let all: SQL = "SELECT * FROM \"t\""
      @Sendable func columns(_ tx: SQLiteReadTx) throws -> [String] {
        try tx.rows(all).map { row in
          let y: Int64? = (try? row["y"]) ?? nil
          return "x \(try row["x"] as Int64) y \(y.map(String.init) ?? "none")"
        }
      }
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await db.read { tx in try columns(tx) } == ["x 1 y none"])
      #expect(try await db.write { tx in try columns(tx) } == ["x 1 y none"])
      try await db.write { tx in
        try tx.execute("ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER NOT NULL DEFAULT 7")
      }
      #expect(try await db.read { tx in try columns(tx) } == ["x 1 y 7"])
      #expect(try await db.write { tx in try columns(tx) } == ["x 1 y 7"])
    }
  }

  @Test func theStatementsKeptAreBoundedAndTheOneUsedLongestAgoGoesFirst() async throws {
    try await withScratch { folder in
      let connection = try Connection(
        path: folder.appending(path: "kept.db").path, writer: true, busyTimeout: .seconds(1))
      defer { connection.close() }
      _ = try connection.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", [])
      let first = "INSERT INTO \"t\" (\"x\") VALUES (0)"
      let again = "UPDATE \"t\" SET \"x\" = \"x\" WHERE \"x\" < 0"
      // the CREATE, `again` and the INSERTs fill the limit exactly; `again` runs after each, so it is never the one
      // used longest ago, though it was prepared before them all
      _ = try connection.execute(again, [])
      for n in 0..<(Connection.keptLimit - 2) {
        _ = try connection.execute("INSERT INTO \"t\" (\"x\") VALUES (\(n))", [])
        _ = try connection.execute(again, [])
      }
      #expect(connection.keptCount == Connection.keptLimit)
      // two more: the CREATE goes, then the first INSERT
      _ = try connection.execute("INSERT INTO \"t\" (\"x\") VALUES (-1)", [])
      _ = try connection.execute("INSERT INTO \"t\" (\"x\") VALUES (-2)", [])
      #expect(connection.keptCount == Connection.keptLimit)
      #expect(connection.keeps(again))
      #expect(!connection.keeps(first))
      // dropped, and prepared again like any other
      #expect(try connection.execute(first, []) == 1)
      #expect(connection.keptCount == Connection.keptLimit)
    }
  }

  /// Written with the schema's name and no TEMP, SQLite tells the authorizer nothing temporary is made: the write is
  /// refused by what it wrote, and nothing of it stays, whether or not the body let the refusal out.
  @Test(arguments: [
    "CREATE TABLE temp.\"t\" (\"x\" INTEGER)", "CREATE VIEW temp.\"mine\" AS SELECT 1 AS \"x\"",
    "CREATE TRIGGER temp.\"mine\" AFTER INSERT ON \"t\" BEGIN DELETE FROM \"t\"; END",
  ])
  func aTemporaryObjectNamedByItsSchemaIsRefusedAndNothingOfItStays(_ making: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.connectionSetting(sql: making)) {
        try await db.write { tx in try tx.execute(SQL(trusted: making)) }
      }
      await #expect(throws: SQLiteError.connectionSetting(sql: making)) {
        try await db.write { tx in
          _ = try? tx.execute(SQL(trusted: making))
          _ = try? tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        }
      }
      let left: [Int64] = try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return [
          try tx.row("SELECT count(*) AS \"n\" FROM sqlite_temp_schema")?["n"] ?? -1,
          try tx.row("SELECT count(*) AS \"n\" FROM main.\"t\"")?["n"] ?? -1,
        ]
      }
      #expect(left == [0, 1])
    }
  }

  /// An open that fails after its connection ran a statement releases the connection: its file is no longer open.
  @Test func anOpenThatFailsLeavesNoFileOpen() async throws {
    try await withScratch { folder in
      let name = "read-only-\(UUID().uuidString).db"
      let path = folder.appending(path: name).path
      #expect(FileManager.default.createFile(atPath: path, contents: Data()))
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
      #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path) }
      #expect(openPaths().filter { $0.hasSuffix(name) } == [])
    }
  }

  @Test func aFileThatCannotBeOpenedIsNamed() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "no-such-folder/test.db").path
      let refused = #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path) }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(failure.code == 14)
      #expect(refused?.description.contains(path) == true)
    }
  }

  @Test func theOpeningCallersUseHasFourReadersAndWaitsTenSeconds() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path)
      let waits = try await [
        db.write { tx in try tx.row("PRAGMA busy_timeout")?["timeout"] as Int64? },
        db.read { tx in try tx.row("PRAGMA busy_timeout")?["timeout"] as Int64? },
      ]
      #expect(waits == [10_000, 10_000])
      // four reads hold a reader each; the fifth waits for one
      let latch = Latch()
      let holders = (0..<4).map { _ in Task { try await db.read { _ in try latch.hold() } } }
      for _ in 0..<4 { try await latch.waitEntered() }
      let fifth = Task { try await db.read { _ in } }
      try await until { db.queuedReads > 0 }
      #expect(db.readerCount == 4)
      for _ in 0..<4 { latch.release() }
      for holder in holders { try await holder.value }
      try await fifth.value
    }
  }

  @Test func eachConnectionIsConfiguredAsStated() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      @Sendable func pragmas(_ tx: SQLiteReadTx) throws -> [String: Int64] {
        var out: [String: Int64] = [:]
        for name in [
          "foreign_keys", "synchronous", "recursive_triggers", "query_only", "busy_timeout",
        ] {
          out[name] = try tx.row(SQL(trusted: "PRAGMA \(name)"))?[
            name == "busy_timeout" ? "timeout" : name]
        }
        return out
      }
      let reader = try await db.read { tx in try pragmas(tx) }
      let writer = try await db.write { tx in try pragmas(tx) }
      #expect(
        reader == [
          "foreign_keys": 1, "synchronous": 2, "recursive_triggers": 0, "query_only": 1,
          "busy_timeout": 10_000,
        ])
      #expect(
        writer == [
          "foreign_keys": 1, "synchronous": 2, "recursive_triggers": 0, "query_only": 0,
          "busy_timeout": 10_000,
        ])
      #expect(
        try await db.write { tx in try tx.row("PRAGMA journal_mode")?["journal_mode"] } == "wal")
    }
  }
}
