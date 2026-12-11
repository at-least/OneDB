// The file is an ordinary SQLite file: another library's connection may have made it and left it out of WAL, and
// another connection reads it while this package holds it open.
import CSwiftSQLite
import Foundation
import SwiftSQLite
import Testing

/// Runs `sql` on a connection of the test's own, opened with `flags` and closed after; the first column of its rows.
func elsewhere(_ path: String, _ flags: Int32, _ sql: String) throws -> [String] {
  var handle: OpaquePointer?
  defer { sqlite3_close_v2(handle) }
  guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
    throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: path])
  }
  var statement: OpaquePointer?
  defer { sqlite3_finalize(statement) }
  guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
    throw CocoaError(
      .fileReadUnknown,
      userInfo: [NSDebugDescriptionErrorKey: String(cString: sqlite3_errmsg(handle))])
  }
  var out: [String] = []
  while sqlite3_step(statement) == SQLITE_ROW {
    out.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL")
  }
  return out
}

@Suite struct FileTests {
  @Test func aFileAnotherConnectionMadeAndLeftOutOfWALOpens() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "other.db").path
      let made = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
      #expect(try elsewhere(path, made, "PRAGMA journal_mode = DELETE") == ["delete"])
      _ = try elsewhere(path, made, "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      _ = try elsewhere(path, made, "INSERT INTO \"t\" (\"x\") VALUES (41)")
      let db = try SQLiteDatabase(path: path)
      let read: Int64? = try await db.read { tx in try tx.row("SELECT \"x\" FROM \"t\"")?["x"] }
      #expect(read == 41)
      #expect(
        try await db.write { tx in try tx.row("PRAGMA journal_mode")?["journal_mode"] } == "wal")
    }
  }

  @Test func anotherReadOnlyConnectionReadsTheFileWhileItIsOpenHere() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      let path = folder.appending(path: "test.db").path
      #expect(try elsewhere(path, SQLITE_OPEN_READONLY, "SELECT \"x\" FROM \"t\"") == ["7"])
      #expect(try await count(db) == 1)
    }
  }
}
