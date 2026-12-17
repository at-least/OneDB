import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite struct KeptStatementTests {
  private func writer(in folder: URL) throws -> Connection {
    let connection = try Connection(
      writing: folder.appending(path: "kept.db").path, file: .madeIfMissing,
      busyTimeout: .seconds(1))
    try run("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", on: connection)
    return connection
  }

  private func run(_ sql: String, on connection: Connection) throws {
    _ = try connection.execute(sql, binding: [], pieces: [sql])
  }

  @Test func aConnectionKeepsAsManyAs128StatementsAndNoMore() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      // the CREATE is the first of them
      for n in 2...128 { try run("INSERT INTO \"t\" (\"x\") VALUES (\(n))", on: connection) }
      #expect(
        connection.keptCount == 128,
        "after 128 statements the connection keeps \(connection.keptCount), want each of them")
      try run("INSERT INTO \"t\" (\"x\") VALUES (129)", on: connection)
      try run("INSERT INTO \"t\" (\"x\") VALUES (130)", on: connection)
      #expect(
        connection.keptCount == 128,
        "after 130 statements the connection keeps \(connection.keptCount), want 128")
    }
  }

  @Test func theStatementUsedLongestAgoGoesFirstWhenItWasMadeIsNotLookedAt() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      let usedAgain = "UPDATE \"t\" SET \"x\" = \"x\" WHERE \"x\" < 0"
      let usedOnce = "INSERT INTO \"t\" (\"x\") VALUES (0)"
      try run(usedAgain, on: connection)
      try run(usedOnce, on: connection)
      for n in 4...Connection.keptLimit {
        try run("INSERT INTO \"t\" (\"x\") VALUES (\(n))", on: connection)
      }
      try run(usedAgain, on: connection)
      try run("INSERT INTO \"t\" (\"x\") VALUES (-1)", on: connection)
      try run("INSERT INTO \"t\" (\"x\") VALUES (-2)", on: connection)
      #expect(
        connection.keeps(usedAgain),
        "the connection dropped \(usedAgain), made second but used again just before the last two statements: want it kept"
      )
      #expect(
        !connection.keeps(usedOnce),
        "the connection still keeps \(usedOnce), made third and never used again: want it dropped, as the last two statements each drop the one used longest ago, the CREATE and then this"
      )
    }
  }

  /// SQLite prepares a kept statement again at its step when the schema changed since: its columns are read after.
  @Test func aKeptStatementReadAfterItsTableGainedAColumnHasThatColumnToo() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      try run("INSERT INTO \"t\" (\"x\") VALUES (1)", on: connection)
      let all = "SELECT * FROM \"t\""
      func columns() throws -> [String]? {
        try connection.rows(
          all, binding: [], pieces: [all], readOnly: true, atMostOne: false,
          oneColumn: false
        ).first?.columns.names
      }
      #expect(try columns() == ["x"])
      try run("ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER NOT NULL DEFAULT 7", on: connection)
      #expect(connection.keeps(all), "the SELECT is no longer kept, so this test reads a new one")
      #expect(try columns() == ["x", "y"])
    }
  }
}
