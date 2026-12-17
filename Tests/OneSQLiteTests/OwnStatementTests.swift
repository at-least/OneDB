import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite struct OwnStatementTests {
  /// SQLite has no way to make one of the package's own statements fail on purpose: one that cannot run stands for it.
  @Test func aFailureOfAStatementOfThePackageInsideACallNamesTheCallersStatement() async throws {
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "own.db").path, file: .madeIfMissing,
        busyTimeout: .seconds(1))
      defer { connection.close() }
      let callers = "INSERT INTO \"t\" (\"x\") VALUES (1)"
      let refused = #expect(throws: SQLiteError.self) {
        _ = try connection.answerOfOwn("SELECT \"x\" FROM \"missing\"", inCallOf: callers)
      }
      #expect(
        refused
          == .failed(
            SQLiteFailure(
              code: SQLITE_ERROR, extendedCode: SQLITE_ERROR, message: "no such table: missing",
              sql: callers, step: .statement)))
    }
  }

  /// Only another program gives a table such a name.
  @Test func aViolationInATableWhoseNameIsNotUTF8IsToldWithItsBrokenCharacterReplaced() async throws
  {
    try await withScratch { folder in
      let path = folder.appending(path: "named.db").path
      unsafe sqlite3_close_v2(
        try otherConnection(
          path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
          running: """
            PRAGMA foreign_keys = OFF;
            CREATE TABLE "p" ("id" INTEGER PRIMARY KEY);
            CREATE TABLE "cZ" ("p" INTEGER REFERENCES "p" ("id"));
            INSERT INTO "cZ" VALUES (7);
            PRAGMA writable_schema = ON;
            UPDATE sqlite_schema SET "name" = 'c' || CAST(X'FF' AS TEXT), "tbl_name" = 'c' || CAST(X'FF' AS TEXT),
              "sql" = replace("sql", 'Z', CAST(X'FF' AS TEXT)) WHERE "name" = 'cZ';
            """))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      await #expect(
        throws: SQLiteError.foreignKeyViolations([
          SQLiteForeignKeyViolation(table: "c\u{FFFD}", rowID: 1, parent: "p")
        ])
      ) {
        try await db.writeWithoutForeignKeys { _ in }
      }
      await db.close()
    }
  }
}
