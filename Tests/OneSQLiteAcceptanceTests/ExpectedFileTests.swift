import Foundation
import OneSQLite
import TestSupport
import Testing

private let notADatabase =
  "file is not a database: give the path the database is at, or open a path where nothing is as .madeIfMissing to make one there"

/// What an open does with what it finds at the path, by what its caller expects there.
@Suite struct ExpectedFileTests {
  @Test(arguments: ["absent.db", "no-such-folder/absent.db"])
  func aPathWithNoFileIsRefusedWhereOneMustExistAndNoneIsMade(_ name: String) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: name).path
      let refused = #expect(throws: SQLiteError.noFile(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "no file is at `\(path)`, which was opened as .mustExist: give the path the database is at, or make one there, in a folder that is there, with SQLiteDatabase(path: \"\(path)\", file: .mustBeNew)"
      )
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(left == [])
    }
  }

  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aDatabaseThatIsThereIsOpenedWithItsRows(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      await made.close()
      let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path, file: file)
      #expect(try await rowCountOfT(in: db) == 1)
      await db.close()
    }
  }

  @Test func aFileThatMustBeNewIsRefusedWhereOneIsWhichIsNotTouched() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let bytes = Data("no database".utf8)
      try bytes.write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.fileExists(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #expect(
        refused?.description
          == "something is at `\(path)` already, where .mustBeNew makes a file: give a path where nothing is, or open the database there with SQLiteDatabase(path: \"\(path)\", file: .mustExist)"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == bytes)
    }
  }

  @Test(arguments: [SQLiteFile.mustBeNew, .madeIfMissing])
  func aFileIsMadeWhereNoneIsAndTakesWrites(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "new.db").path
      let db = try SQLiteDatabase(path: path, file: file)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      #expect(try await rowCountOfT(in: db) == 0)
      await db.close()
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["new.db"])
    }
  }

  @Test func aNewFileInNoFolderIsToldTheSystemsReason() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "no-such-folder/new.db").path
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #expect(
        refused?.description
          == "SQLite cannot open `\(path)` (14): No such file or directory; its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
      )
    }
  }

  /// The log of a database deleted without its side files: its rows are of no file made after it.
  @Test func aNewFileTakesNoRowsFromALogLeftAtItsPath() async throws {
    try await withScratch { folder in
      let old = try await freshDatabase(folder)
      try await old.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let path = folder.appending(path: "new.db").path
      try FileManager.default.copyItem(
        atPath: folder.appending(path: "test.db-wal").path, toPath: path + "-wal")
      let db = try SQLiteDatabase(path: path, file: .mustBeNew)
      let tables: Int64? = try await db.read { tx in
        try tx.value("SELECT count(*) FROM sqlite_schema")
      }
      #expect(tables == 0)
      await db.close()
      await old.close()
    }
  }

  @Test(arguments: [
    (SQLiteFile.mustExist, "", "the file is empty, so no database, and .mustExist makes none"),
    (.mustExist, "!", notADatabase),
    (.madeIfMissing, "!", notADatabase),
    (.madeIfMissing, "a note of one line\n", "file is not a database"),
  ])
  func aFileThatHoldsNoDatabaseIsRefusedAndKeptAsItIs(
    _ file: SQLiteFile, _ holding: String, _ words: String
  ) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "other.txt").path
      try Data(holding.utf8).write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .\(file)) of a file that holds \(holding.debugDescription) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.isNotADatabase, "the code is \(failure.code)")
      #expect(failure.message.hasPrefix(words), "it says: \(failure.message)")
      #expect(try Data(contentsOf: URL(filePath: path)) == Data(holding.utf8))
    }
  }

  @Test func anEmptyFileIsMadeADatabaseWhereOneMayBeMade() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path))
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      #expect(try await rowCountOfT(in: db) == 0)
      await db.close()
    }
  }
}
