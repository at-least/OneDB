// What a body may say, and what is refused before SQLite runs it.
import Foundation
import SwiftSQLite
import Testing

@Suite struct StatementTests {
  /// The trial: sqlite-nio ran the first of two statements and dropped the second silently.
  @Test func aSecondStatementInOneCallIsRefusedAndNothingRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql = "INSERT INTO \"t\" (\"x\") VALUES (1); INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.severalStatements(sql: sql)) {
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
          try tx.execute(control)
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        }
      }
      #expect(try await count(db) == 0, "the write's first row was rolled back with it")
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await count(db) == 1)
    }
  }

  @Test func bindsAreOnePerParameter() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let two = "INSERT INTO \"t\" (\"x\") VALUES (? + ?)"
      await #expect(throws: SQLiteError.bindCount(sql: two, parameters: 2, binds: 1)) {
        try await db.write { tx in try tx.execute(two, [1]) }
      }
      await #expect(throws: SQLiteError.bindCount(sql: two, parameters: 2, binds: 3)) {
        try await db.write { tx in try tx.execute(two, [1, 2, 3]) }
      }
      // ?1 twice is one parameter
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (?1 + ?1)", [4]) }
      #expect(try await db.read { tx in try tx.row("SELECT \"x\" FROM \"t\"")?["x"] } == Int64(8))
    }
  }

  @Test func executeIsForStatementsWithoutRowsAndRowsForThoseWith() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.wrongCall(sql: "SELECT 1 AS \"x\"", returnsRows: true)) {
        try await db.write { tx in try tx.execute("SELECT 1 AS \"x\"") }
      }
      let insert = "INSERT INTO \"t\" (\"x\") VALUES (1)"
      await #expect(throws: SQLiteError.wrongCall(sql: insert, returnsRows: false)) {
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

  @Test func aReadMayNotWrite() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql = "INSERT INTO \"t\" (\"x\") VALUES (1) RETURNING \"x\""
      await #expect(throws: SQLiteError.writeInRead(sql: sql)) {
        _ = try await db.read { tx in try tx.rows(sql) }
      }
      #expect(try await count(db) == 0)
    }
  }

  @Test func rowRefusesASecondRow() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)") }
      let sql = "SELECT \"x\" FROM \"t\""
      await #expect(throws: SQLiteError.severalRows(sql: sql)) {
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
      var options = SQLiteOptions()
      options.busyTimeout = .milliseconds(50)
      let other = try SQLiteDatabase(path: folder.appending(path: "test.db").path, options: options)
      let latch = Latch()
      let holder = Task { try await db.write { _ in latch.hold() } }
      await latch.waitEntered()
      do {
        try await other.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
        Issue.record("wrote while another connection held the lock")
      } catch SQLiteError.busy(let failure) {
        #expect(failure.code == 5)
        #expect(failure.sql == "BEGIN IMMEDIATE")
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
    #expect(throws: SQLiteError.noFile(path: ":memory:")) {
      _ = try SQLiteDatabase(path: ":memory:")
    }
    #expect(throws: SQLiteError.noFile(path: "")) { _ = try SQLiteDatabase(path: "") }
  }

  @Test func eachConnectionIsConfiguredAsStated() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      @Sendable func pragmas(_ tx: SQLiteReadTx) throws -> [String: Int64] {
        var out: [String: Int64] = [:]
        for name in [
          "foreign_keys", "synchronous", "recursive_triggers", "query_only", "busy_timeout",
        ] {
          out[name] = try tx.row("PRAGMA \(name)")?[name == "busy_timeout" ? "timeout" : name]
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
