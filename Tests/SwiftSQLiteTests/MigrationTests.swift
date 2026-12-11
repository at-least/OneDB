// The migrator: named steps in order, each once, in a write of its own, recorded where GRDB records them.
import Foundation
import SwiftSQLite
import Testing

@Suite struct MigrationTests {
  func steps(_ names: [String], _ ran: Events, failing: String? = nil) -> [SQLiteMigration] {
    names.map { name in
      SQLiteMigration(name) { tx in
        ran.add(name)
        try tx.execute("CREATE TABLE \"\(name)\" (\"x\" INTEGER) STRICT")
        if name == failing { throw CancellationError() }
      }
    }
  }

  @Test func stepsRunInOrderOnceEach() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "m.db").path)
      let ran = Events()
      #expect(try await db.appliedMigrations() == [])
      try await db.migrate(steps(["a", "b"], ran))
      try await db.migrate(steps(["a", "b", "c"], ran))
      #expect(ran.list == ["a", "b", "c"])
      #expect(try await db.appliedMigrations() == ["a", "b", "c"])
    }
  }

  @Test func aFileHoldingAnUnknownStepIsRefusedBeforeAnythingIsWritten() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "m.db").path)
      let ran = Events()
      try await db.migrate(steps(["a", "b"], ran))
      await #expect(throws: SQLiteError.unknownMigrations(["b"])) {
        try await db.migrate(steps(["a", "c"], ran))
      }
      #expect(ran.list == ["a", "b"])
      #expect(try await db.appliedMigrations() == ["a", "b"])
    }
  }

  @Test func aNameTwiceIsRefused() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "m.db").path)
      let ran = Events()
      await #expect(throws: SQLiteError.duplicateMigration("a")) {
        try await db.migrate(steps(["a", "b", "a"], ran))
      }
      #expect(ran.list == [])
    }
  }

  @Test func aStepThatThrowsLeavesNoTraceAndTheStepsBeforeItStand() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "m.db").path)
      let ran = Events()
      await #expect(throws: CancellationError.self) {
        try await db.migrate(steps(["a", "b", "c"], ran, failing: "b"))
      }
      #expect(try await db.appliedMigrations() == ["a"])
      let tables: [String] = try await db.read { tx in
        try tx.rows(
          "SELECT \"name\" FROM \"sqlite_schema\" WHERE \"type\" = 'table' ORDER BY \"name\""
        ).map {
          try $0["name"]
        }
      }
      #expect(tables == ["a", "grdb_migrations"])
    }
  }

  /// A file GRDB's DatabaseMigrator migrated (its statement and row, as muse's files hold them) reads as migrated.
  @Test func aFileGRDBMigratedReadsAsMigrated() async throws {
    try await withScratch { folder in
      let db = try SQLiteDatabase(path: folder.appending(path: "m.db").path)
      try await db.write { tx in
        try tx.execute("CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
        try tx.execute("INSERT INTO grdb_migrations (identifier) VALUES ('v1')")
      }
      let ran = Events()
      try await db.migrate(steps(["v1"], ran))
      #expect(ran.list == [])
      #expect(try await db.appliedMigrations() == ["v1"])
    }
  }
}
