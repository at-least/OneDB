// What only the unit tests share: a database opened through the internal initializer.
import Foundation

@testable import SQLite

/// A database on a fresh file in `folder` with `readers` readers and one table `t(x INTEGER NOT NULL)`. A test that
/// names neither number calls TestSupport's `freshDatabase(_:)`, which opens as a caller does.
func freshDatabase(_ folder: URL, readers: Int, busyTimeout: Duration = .seconds(10)) async throws
  -> SQLiteDatabase
{
  let db = try SQLiteDatabase(
    path: folder.appending(path: "test.db").path, readers: readers, busyTimeout: busyTimeout)
  try await db.write { tx in
    try tx.execute("CREATE TABLE IF NOT EXISTS \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}
