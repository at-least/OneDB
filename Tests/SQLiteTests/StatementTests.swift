// What needs an internal to be seen: another database's lock met within a short wait, the statements a connection
// keeps, and the reader count of the public initializer.
import Foundation
import TestSupport
import Testing

@testable import SQLite

@Suite(.timeLimit(.minutes(1))) struct StatementTests {
  /// Another database on the file holds the write lock past this one's busy timeout. In the caller's words: it
  /// wrote a write, never BEGIN IMMEDIATE.
  @Test func aWriteBehindAnotherDatabasesLockIsBusyAndToldItCouldNotStart() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, readers: 1, busyTimeout: .milliseconds(50))
      let latch = Latch()
      let holder = Task { try await db.write { _ in try latch.hold() } }
      try await latch.waitEntered()
      let refused = await #expect(throws: SQLiteError.self) {
        try await other.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      }
      latch.release()
      try await holder.value
      guard case .busy(let failure) = refused else {
        Issue.record(
          "the write beside another database's held lock threw \(String(describing: refused)), want .busy"
        )
        return
      }
      #expect(failure.code == 5)
      #expect(failure.sql == "BEGIN IMMEDIATE")
      let words = SQLiteError.busy(failure).description
      #expect(words.hasPrefix("the write could not start"), "it says: \(words)")
      #expect(!words.contains("BEGIN IMMEDIATE"), "it says: \(words)")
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

  /// Four reads hold a reader each; the fifth waits for one.
  @Test func theOpeningCallersUseHasFourReaders() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path)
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
