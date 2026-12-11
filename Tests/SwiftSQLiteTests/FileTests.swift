// The file is an ordinary SQLite file: another library's connection may have made it and left it out of WAL, and
// another connection reads it while this package holds it open.
import CSwiftSQLite
import Foundation
import Testing

@testable import SwiftSQLite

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
  @Test func aFileThatIsNoDatabaseIsRefusedByItsPath() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "notes.db").path
      #expect(
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x21, count: 300)))
      let refused = #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path) }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(failure.code == SQLITE_NOTADB)
      #expect(openPaths().filter { $0.contains(folder.lastPathComponent) } == [])
    }
  }

  /// A file another connection holds locked for longer than the wait is refused by its path.
  @Test func aFileLockedByAnotherConnectionIsRefusedByItsPath() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      var handle: OpaquePointer?
      defer { sqlite3_close_v2(handle) }
      #expect(
        sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
      )
      #expect(
        sqlite3_exec(handle, "CREATE TABLE \"held\" (\"x\"); BEGIN EXCLUSIVE", nil, nil, nil)
          == SQLITE_OK)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, readers: 1, busyTimeout: .milliseconds(20))
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(failure.code == SQLITE_BUSY)
      #expect(refused?.description.contains("another connection holds its lock") == true)
    }
  }

  /// C ends a string at a NUL: the file opened would be the one named by what stands before it.
  @Test func aPathHoldingANULIsRefusedAndNoFileIsMade() async throws {
    try await withScratch { folder in
      let before = folder.appending(path: "short").path
      let path = before + "\0.db"
      let refused = #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path) }
      guard case .cannotOpen(path, _) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(!FileManager.default.fileExists(atPath: before))
    }
  }

  /// SQLite converts the text of a file kept in UTF-16 on its way in and out; its length is asked after the text.
  @Test func aFileKeptInUTF16GivesAndTakesTheSameText() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      var handle: OpaquePointer?
      #expect(
        sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
      )
      let made = sqlite3_exec(
        handle,
        "PRAGMA encoding = 'UTF-16le'; CREATE TABLE \"words\" (\"word\" TEXT NOT NULL) STRICT", nil,
        nil,
        nil)
      #expect(made == SQLITE_OK)
      #expect(sqlite3_close_v2(handle) == SQLITE_OK)
      let db = try SQLiteDatabase(path: path)
      let words = ["テスト", "a\0b", "", "😀 é"]
      let read: [String] = try await db.write { tx in
        #expect(try tx.row("PRAGMA encoding")?["encoding"] == "UTF-16le")
        for word in words { try tx.execute("INSERT INTO \"words\" (\"word\") VALUES (\(word))") }
        return try tx.rows(
          "SELECT \"word\" FROM \"words\" WHERE \"word\" IN (\(words)) ORDER BY rowid"
        )
        .map { try $0["word"] }
      }
      #expect(read == words)
    }
  }

  /// A checkpoint from another connection copies the log into the file; the read under way keeps what it saw.
  @Test func aReadsSnapshotOutlivesACheckpoint() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let path = folder.appending(path: "test.db").path
      let latch = Latch()
      let read = Task {
        try await db.read { tx in
          let first: Int64? = try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"]
          try latch.hold()
          let second: Int64? = try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"]
          return [first, second]
        }
      }
      try await latch.waitEntered()
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      _ = try elsewhere(path, SQLITE_OPEN_READWRITE, "PRAGMA wal_checkpoint")
      latch.release()
      #expect(try await read.value == [0, 0])
      #expect(try await count(db) == 1)
    }
  }

  /// A statement left where it stopped would keep its connection's read of the file open, and no checkpoint could
  /// empty the log: asked from a connection that does not wait.
  @Test func aCallThatThrewAfterItsFirstRowHoldsNoReadOpen() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      let path = folder.appending(path: "test.db").path
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)") }
      let sql: SQL = "SELECT \"x\" FROM \"t\""
      await #expect(throws: SQLiteError.severalRows(sql: sql.text)) {
        _ = try await db.read { tx in try tx.row(sql) }
      }
      await #expect(throws: SQLiteError.severalRows(sql: sql.text)) {
        _ = try await db.write { tx in try tx.row(sql) }
      }
      #expect(
        try elsewhere(path, SQLITE_OPEN_READWRITE, "PRAGMA wal_checkpoint(TRUNCATE)") == ["0"])
    }
  }

  /// Every connection's file is closed once the database is let go, the statements each kept with it.
  @Test func aDatabaseLetGoHoldsNoFileOpen() async throws {
    try await withScratch { folder in
      do {
        let db = try await freshDatabase(folder, readers: 3)
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(1))") }
        for _ in 0..<6 { #expect(try await count(db) == 1) }
        #expect(openPaths().contains { $0.contains(folder.lastPathComponent) })
      }
      try await until { !openPaths().contains { $0.contains(folder.lastPathComponent) } }
    }
  }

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
