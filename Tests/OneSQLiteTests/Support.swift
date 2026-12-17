import CSQLite
import Foundation

@testable import OneSQLite

/// Thrown by `otherConnection` where SQLite refused its open or its SQL.
struct SQLiteSaid: Error, CustomStringConvertible {
  let call: String
  let code: Int32
  let message: String
  let file: String
  let line: Int
  var description: String {
    "otherConnection(_:flags:running:), called at \(file):\(line): SQLite answered \(call) with code \(code), \(message), wanted SQLITE_OK (0): "
      + "correct the path, the flags or the SQL given there, or what already holds the file"
  }
}

/// Opens the file at `path` through SQLite's C API, beside any connection of the package, and runs `sql` on it. The
/// connection returned holds what `sql` left open (a lock, a transaction) until the caller closes it with
/// `sqlite3_close_v2`.
func otherConnection(
  _ path: String, flags: Int32, running sql: String, file: String = #fileID, line: Int = #line
) throws -> OpaquePointer {
  var opened: OpaquePointer?
  let code = unsafe sqlite3_open_v2(path, &opened, flags, nil)
  guard code == SQLITE_OK, let opened = unsafe opened else {
    let said = unsafe SQLiteSaid(
      call: "sqlite3_open_v2 of \(path) with flags \(flags)", code: code,
      message: String(cString: sqlite3_errmsg(opened)), file: file, line: line)
    unsafe sqlite3_close_v2(opened)
    throw said
  }
  let ran = unsafe sqlite3_exec(opened, sql, nil, nil, nil)
  guard ran == SQLITE_OK else {
    let said = unsafe SQLiteSaid(
      call: "sqlite3_exec on \(path) of \(sql)", code: ran,
      message: String(cString: sqlite3_errmsg(opened)), file: file, line: line)
    unsafe sqlite3_close_v2(opened)
    throw said
  }
  return unsafe opened
}

/// TestSupport's `freshDatabase(_:)` with the two settings that only the package's internal init takes.
func freshDatabase(_ folder: URL, readers: Int, busyTimeout: Duration = .seconds(10)) async throws
  -> SQLiteDatabase
{
  let db = try SQLiteDatabase(
    path: folder.appending(path: "test.db").path, file: .mustBeNew, readers: readers,
    busyTimeout: busyTimeout)
  try await db.write { tx in
    try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}
