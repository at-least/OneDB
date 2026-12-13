import CSQLite
import Foundation

@testable import OneDB

struct SQLiteSaid: Error, CustomStringConvertible {
  let code: Int32
  let message: String
  var description: String { "SQLite said \(code): \(message)" }
}

/// Holds what `sql` left open (a lock, a transaction) until the caller closes it with `sqlite3_close_v2`.
func otherConnection(_ path: String, flags: Int32, running sql: String) throws -> OpaquePointer {
  var opened: OpaquePointer?
  let code = unsafe sqlite3_open_v2(path, &opened, flags, nil)
  guard code == SQLITE_OK, let opened = unsafe opened else {
    unsafe sqlite3_close_v2(opened)
    throw SQLiteSaid(code: code, message: "cannot open \(path)")
  }
  let ran = unsafe sqlite3_exec(opened, sql, nil, nil, nil)
  guard ran == SQLITE_OK else {
    let said = unsafe SQLiteSaid(code: ran, message: String(cString: sqlite3_errmsg(opened)))
    unsafe sqlite3_close_v2(opened)
    throw said
  }
  return unsafe opened
}

func freshDatabase(_ folder: URL, readers: Int, busyTimeout: Duration = .seconds(10)) async throws
  -> SQLiteDatabase
{
  let db = try SQLiteDatabase(
    path: folder.appending(path: "test.db").path, file: .madeIfMissing, readers: readers,
    busyTimeout: busyTimeout)
  try await db.write { tx in
    try tx.execute("CREATE TABLE IF NOT EXISTS \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}
