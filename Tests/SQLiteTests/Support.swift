import Foundation

@testable import SQLite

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
