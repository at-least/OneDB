import OneSQLite
import TestSupport
import Testing

@Suite struct AlterTests {
  /// SQLite gives such a statement a column, that of its check of the rows already there.
  @Test(arguments: [
    "ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER NOT NULL",
    "ALTER TABLE \"t\" ADD CONSTRAINT \"small\" CHECK (\"x\" < 9)",
  ])
  func anAlterThatChecksTheRowsAlreadyThereReturnsNoRowsAndIsRunWithExecute(_ text: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql = SQL(trusted: text)
      await #expect(throws: SQLiteError.wrongCall(sql: text, returnsRows: false)) {
        try await db.write { tx in try tx.rows(sql).count }
      }
      let columns = try await db.write { tx in try tx.prepare(sql) }
      #expect(columns == [])
      try await db.write { tx in try tx.execute(sql) }
      let kept: String? = try await db.read { tx in
        try tx.value("SELECT \"sql\" FROM sqlite_schema WHERE \"name\" = 't'")
      }
      let added = text.contains("CONSTRAINT") ? "\"small\"" : "\"y\""
      #expect(kept?.contains(added) == true, "the table is kept as \(kept ?? "nothing")")
    }
  }

  @Test func anAlterTheRowsAlreadyThereDoNotMeetIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER NOT NULL")
        }
      }
      #expect(
        refused?.description.contains("Cannot add a NOT NULL column with default value NULL")
          == true,
        "it says: \(refused?.description ?? "nothing")")
    }
  }

  @Test(arguments: [
    "ALTER TABLE \"t\" ADD CONSTRAINT \"small\" CHECK (\"x\" < 9)",
    "ALTER TABLE \"t\" ALTER COLUMN \"x\" SET NOT NULL",
    "ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER NOT NULL DEFAULT 3",
    "ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER GENERATED ALWAYS AS (\"x\" + 1) VIRTUAL NOT NULL",
  ])
  func anAlterThatTheRowsAlreadyThereMeetIsRunAndLeavesThem(_ text: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)")
        try tx.execute(SQL(trusted: text))
      }
      #expect(try await rowCountOfT(in: db) == 3)
    }
  }
}
