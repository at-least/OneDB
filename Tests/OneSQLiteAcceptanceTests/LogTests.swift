import Foundation
import OneSQLite
import TestSupport
import Testing

extension FileTests {
  /// SQLite runs no checkpoint before 1000 pages: the table reaches the file only through `close()`.
  @Test func aCopyOfTheFileWithoutItsLogLacksACommittedTableUntilClose() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "whole.db").path
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"made\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"made\" (\"x\") VALUES (7)")
      }
      @Sendable func tablesOfACopy(_ name: String) async throws -> [String] {
        let copy = folder.appending(path: name).path
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        let copied = try SQLiteDatabase(path: copy, file: .madeIfMissing)
        let tables: [String] = try await copied.read { tx in
          try tx.values("SELECT \"name\" FROM \"sqlite_schema\" WHERE \"type\" = 'table'")
        }
        await copied.close()
        return tables
      }
      let before = try await tablesOfACopy("before.db")
      #expect(
        before == [],
        "a copy of the file without its log, taken before close(), has the tables \(before), want none: the write is in the log alone"
      )
      await db.close()
      #expect(
        !FileManager.default.fileExists(atPath: path + "-wal"),
        "the log file is still beside the database after close(), want it gone")
      let after = try await tablesOfACopy("after.db")
      #expect(
        after == ["made"],
        "a copy of the file taken after close() has the tables \(after), want [\"made\"]")
    }
  }

  /// SQLite's log keeps the pages written before the delete until it is emptied into the file.
  @Test func aDeletedRowsTextStaysInTheLogUntilCloseAndIsInNoFileAfter() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let secret = "a-text-to-forget-" + String(repeating: "q", count: 40)
      #expect(!folder.path.contains(secret))
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(secret))")
      }
      try await db.write { tx in
        try tx.execute("DELETE FROM \"notes\" WHERE \"body\" = \(secret)")
      }
      func filesHolding(_ text: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().filter { name in
          try Data(contentsOf: folder.appending(path: name)).range(of: Data(text.utf8)) != nil
        }
      }
      let before = try filesHolding(secret)
      #expect(
        before == ["test.db-wal"],
        "before close() the deleted text is in \(before), want the log file alone")
      await db.close()
      let after = try filesHolding(secret)
      #expect(after == [], "after close() the deleted text is still in \(after), want no file")
    }
  }
}

extension FileTests {
  /// A statement SQLite still holds keeps its connection's file open past `close()`.
  @Test(arguments: ["more statements than a connection keeps", "a prepare", "a refused statement"])
  func closeLeavesNoFileOpenAfter(_ what: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        switch what {
        case "more statements than a connection keeps":
          for n in 0..<200 {
            let found: Int? = try tx.value("SELECT \(literal: n)")
            #expect(found == n)
          }
        case "a prepare": try tx.prepare("SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1)")
        default:
          let byHand: SQL = "SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1) OR \"x\" = ?"
          #expect(throws: SQLiteError.handParameter(sql: byHand.text)) { try tx.rows(byHand) }
        }
      }
      await db.close()
      let open = try openPaths().filter { $0.contains(folder.lastPathComponent) }
      #expect(open == [], "after \(what) and close() these files are still open: \(open)")
    }
  }
}
