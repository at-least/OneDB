import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct StatementTests {
  @Test func aSecondStatementInOneCallIsRefusedAndNothingRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1); INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.severalStatements(sql: sql.text)) {
        try await db.write { tx in try tx.execute(sql) }
      }
      #expect(try await rowCountOfT(in: db) == 0)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3); -- done\n /* c */ ;  ")
      }
      #expect(try await rowCountOfT(in: db) == 1)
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
      #expect(
        try await rowCountOfT(in: db) == 0,
        "t has rows after the body that ran \(control) was refused, want none: its first row rolled back with it"
      )
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await rowCountOfT(in: db) == 1)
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
        "INSERT INTO \"t\" (\"x\") SELECT NOT\(1) + ?1",
        "INSERT INTO \"t\" (\"x\") SELECT 1 LIMIT\(1) OFFSET ?1",
        "INSERT INTO \"t\" (\"x\") VALUES (\(1) + \(2) + ?2)",
      ] {
        await #expect(throws: SQLiteError.handParameter(sql: named.text)) {
          try await db.write { tx in try tx.execute(named) }
        }
      }
      let term = "a"
      let both: SQL = "SELECT \"x\" FROM \"t\" WHERE 'a' LIKE '%\(term)%' OR \"x\" = ?"
      await #expect(throws: SQLiteError.valueNotAParameter(sql: both.text, valueNumber: 1)) {
        _ = try await db.read { tx in try tx.rows(both) }
      }
      let named: SQL = "SELECT \"x\" FROM \"t\" WHERE 'a' LIKE '%\(term)%' OR \"x\" = :x"
      await #expect(throws: SQLiteError.handParameter(sql: named.text)) {
        _ = try await db.read { tx in try tx.rows(named) }
      }
      #expect(try await rowCountOfT(in: db) == 0)
      let part = ":value1"
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"q\" (\"c:value1\" INTEGER) STRICT")
      }
      let inAName: SQL = "SELECT \"c\(part)\" AS \"x\", :value1 AS \"y\" FROM \"q\""
      await #expect(throws: SQLiteError.handParameter(sql: inAName.text)) {
        _ = try await db.read { tx in try tx.rows(inAName) }
      }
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
        Issue.record(
          "tx.execute(\(sql)) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint with the extended code \(code)"
        )
        return
      }
      #expect(failure.extendedCode == code)
      #expect(failure.sql == sql)
    }
  }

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
    "PRAGMA user_version = 3", "PRAGMA defer_foreign_keys", "PRAGMA table_info(\"t\")",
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
        "tx.rows(\"PRAGMA wal_checkpoint\") in a write says: \(refused.map { "\($0)" } ?? "no SQLiteError")"
      )
    }
  }

  @Test func textHoldingANULIsRefusedNotCut() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let cut = "INSERT INTO \"t\" (\"x\") VALUES (1)\u{0}; INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.nulInSQL(sql: cut)) {
        try await db.write { tx in try tx.execute(SQL(trusted: cut)) }
      }
      #expect(try await rowCountOfT(in: db) == 0)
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
      #expect(try await rowCountOfT(in: db) == 0)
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

  /// A caller's check of every statement against the schema rests on this.
  @Test func explainPreparesAStatementAgainstTheSchemaAndRunsNothing() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let plan = try await db.write { tx in
        try tx.rows(SQL(trusted: "EXPLAIN INSERT INTO \"t\" (\"x\") VALUES (NULL)"))
      }
      #expect(!plan.isEmpty)
      #expect(try await rowCountOfT(in: db) == 0)
      do {
        _ = try await db.write { tx in
          try tx.rows(SQL(trusted: "EXPLAIN SELECT \"missing\" FROM \"t\" WHERE \"x\" = NULL"))
        }
        Issue.record(
          "tx.rows of an EXPLAIN SELECT of \"missing\", a column the schema lacks, threw nothing, want SQLiteError.failed"
        )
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
      let delete: SQL = "DELETE FROM \"t\""
      await #expect(throws: SQLiteError.writeInRead(sql: delete.text)) {
        _ = try await db.read { tx in try tx.rows(delete) }
      }
      #expect(try await rowCountOfT(in: db) == 0)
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

  @Test func aFileNameIsAPathNeverAURI() async throws {
    let name = "file:OneSQLite-test-\(UUID().uuidString).db?mode=ro"
    let literal = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: name).path
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: literal + suffix)
      }
    }
    let db = try SQLiteDatabase(path: name, file: .madeIfMissing)
    try await db.write { tx in try tx.execute("CREATE TABLE \"a\" (\"b\" INTEGER) STRICT") }
    #expect(
      FileManager.default.fileExists(atPath: literal),
      "no file is at \(literal) after a write to SQLiteDatabase(path: \(name), …), want one: the path taken as a file's name, never as a URI"
    )
    for path in [":memory:", ""] {
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path.debugDescription), file: .madeIfMissing) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        continue
      }
      #expect(failure.message == "the path names no file: give the path of a file on disk")
      #expect(refused?.description.hasSuffix(failure.message) == true)
    }
  }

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
      let left: [Int64?] = try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return [
          try tx.row("SELECT count(*) AS \"n\" FROM sqlite_temp_schema")?["n"],
          try tx.row("SELECT count(*) AS \"n\" FROM main.\"t\"")?["n"],
        ]
      }
      #expect(left == [0, 1])
    }
  }

  @Test func aRefusedSettingTheBodyCatchesLeavesTheWriteToCommit() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        #expect(throws: SQLiteError.connectionSetting(sql: "PRAGMA foreign_keys = OFF")) {
          try tx.execute("PRAGMA foreign_keys = OFF")
        }
        #expect(throws: SQLiteError.connectionSetting(sql: "CREATE TEMP TABLE \"mine\" (\"x\")")) {
          try tx.execute("CREATE TEMP TABLE \"mine\" (\"x\")")
        }
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      let got = try await rowCountOfT(in: db)
      #expect(got == 1, "the write whose body caught two refused settings left \(got) rows, want 1")
    }
  }

  @Test func anOpenThatFailsLeavesNoFileOpen() async throws {
    try await withScratch { folder in
      let name = "read-only-\(UUID().uuidString).db"
      let path = folder.appending(path: name).path
      #expect(FileManager.default.createFile(atPath: path, contents: Data()))
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
      #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path, file: .madeIfMissing) }
      #expect(try openPaths().filter { $0.hasSuffix(name) } == [])
    }
  }

  @Test func aFileThatCannotBeOpenedIsNamed() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "no-such-folder/test.db").path
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .madeIfMissing), whose folder is not there, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.code == 14)
      #expect(refused?.description.contains(path) == true)
    }
  }

  /// busy_timeout is 0, as each connection waits for another's lock with a handler of its own, whose wait OrderTests
  /// shows.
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
          "busy_timeout": 0,
        ])
      #expect(
        writer == [
          "foreign_keys": 1, "synchronous": 2, "recursive_triggers": 0, "query_only": 0,
          "busy_timeout": 0,
        ])
      #expect(
        try await db.write { tx in try tx.row("PRAGMA journal_mode")?["journal_mode"] } == "wal")
    }
  }
}

extension StatementTests {
  @Test func aBrokenRulesFailureHoldsThePrimaryCodeBesideItsOwn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"keys\" (\"k\" INTEGER PRIMARY KEY) STRICT")
          try tx.execute("INSERT INTO \"keys\" (\"k\") VALUES (1), (1)")
        }
      }
      guard case .constraint(let failure) = refused else {
        Issue.record(
          "the INSERT of the PRIMARY KEY 1 twice threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(failure.code == 19)
      #expect(failure.extendedCode == 1555)
    }
  }

  @Test func aReadMayNotWriteThroughRowEither() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1) RETURNING \"x\""
      await #expect(throws: SQLiteError.writeInRead(sql: sql.text)) {
        _ = try await db.read { tx in try tx.row(sql) }
      }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }

  @Test func theWrongCallIsToldTheCallThatFitsItsStatement() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let executed = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("SELECT 1 AS \"x\"") }
      }
      let executedWords = executed?.description ?? ""
      #expect(
        executedWords.contains("read them with tx.rows or tx.row"), "it says: \(executedWords)")
      let read = await #expect(throws: SQLiteError.self) {
        _ = try await db.write { tx in try tx.rows("DELETE FROM \"t\"") }
      }
      let readWords = read?.description ?? ""
      #expect(readWords.contains("run it with tx.execute"), "it says: \(readWords)")
    }
  }
}
