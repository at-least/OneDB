import Foundation
import OneSQLite

// ends this process by SIGALRM after 120 seconds, should the test that started it not kill it
alarm(120)
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
  FileHandle.standardError.write(
    Data(
      ("OneSQLiteCrashChild got \(arguments.count - 1) arguments, wanted one, the path of a database file to make where none is: "
        + "run OneSQLiteCrashChild <path>\n").utf8))
  exit(2)
}
let db = try SQLiteDatabase(path: arguments[1], file: .mustBeNew)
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
  FileHandle.standardOutput.write(Data("inside the second write transaction\n".utf8))
  while true { pause() }
}
