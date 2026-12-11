// What a body may say, and what is refused before SQLite runs it.
import Foundation
import TestSupport
import Testing

@testable import SQLite

@Suite(.timeLimit(.minutes(1))) struct StatementTests {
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
        Issue.record("the insert of a duplicate key threw nothing, want .constraint")
      } catch SQLiteError.constraint(let failure) {
        #expect(failure.extendedCode == 1555)  // SQLITE_CONSTRAINT_PRIMARYKEY
        #expect(failure.sql == "INSERT INTO \"u\" (\"k\") VALUES ('a')")
      }
      do {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"u\" (\"k\", \"t\") VALUES ('b', 9)")
        }
        Issue.record("the insert of a dangling reference threw nothing, want .constraint")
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
        Issue.record("the write beside another connection's held lock threw nothing, want .busy")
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
      _ = try connection.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", binding: [])
      let first = "INSERT INTO \"t\" (\"x\") VALUES (0)"
      let again = "UPDATE \"t\" SET \"x\" = \"x\" WHERE \"x\" < 0"
      // the CREATE, `again` and the INSERTs fill the limit exactly; `again` runs after each, so it is never the one
      // used longest ago, though it was prepared before them all
      _ = try connection.execute(again, binding: [])
      for n in 0..<(Connection.keptLimit - 2) {
        _ = try connection.execute("INSERT INTO \"t\" (\"x\") VALUES (\(n))", binding: [])
        _ = try connection.execute(again, binding: [])
      }
      #expect(connection.keptCount == Connection.keptLimit)
      // two more: the CREATE goes, then the first INSERT
      _ = try connection.execute("INSERT INTO \"t\" (\"x\") VALUES (-1)", binding: [])
      _ = try connection.execute("INSERT INTO \"t\" (\"x\") VALUES (-2)", binding: [])
      #expect(connection.keptCount == Connection.keptLimit)
      #expect(connection.keeps(again))
      #expect(!connection.keeps(first))
      // dropped, and prepared again like any other
      #expect(try connection.execute(first, binding: []) == 1)
      #expect(connection.keptCount == Connection.keptLimit)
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
}
