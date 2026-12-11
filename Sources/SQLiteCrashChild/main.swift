// The crash test's child: `SQLiteCrashChild <path>` commits one row marked "committed", then begins a write of
// 200 rows of 64 KiB each (enough to spill into the WAL), prints "inside" and waits inside that transaction for the
// test to kill it. It ends itself after 120 s (alarm) should the test not.
import Foundation
import SwiftSQLite

alarm(120)
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: SQLiteCrashChild <path>\n".utf8))
  exit(2)
}
let db = try SQLiteDatabase(path: arguments[1])
try await db.write { tx in
  try tx.execute(
    "CREATE TABLE \"t\" (\"id\" INTEGER PRIMARY KEY, \"mark\" TEXT NOT NULL, \"data\" BLOB NOT NULL) STRICT"
  )
  try tx.execute("INSERT INTO \"t\" (\"mark\", \"data\") VALUES ('committed', zeroblob(10))")
}
try await db.write { tx in
  for _ in 0..<200 {
    try tx.execute("INSERT INTO \"t\" (\"mark\", \"data\") VALUES ('half', randomblob(65536))")
  }
  FileHandle.standardOutput.write(Data("inside\n".utf8))
  while true { pause() }
}
