import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite struct SearchTests {
  private func freshDatabaseWithNotesIndex(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      try tx.execute(
        "CREATE TABLE \"notes\" (\"id\" INTEGER PRIMARY KEY, \"title\" TEXT NOT NULL) STRICT")
      try tx.execute(
        "CREATE VIRTUAL TABLE \"notes_fts\" USING fts5(\"title\", content='notes', content_rowid='id', tokenize='unicode61')"
      )
      try tx.execute(
        "CREATE TRIGGER \"notes_added\" AFTER INSERT ON \"notes\" BEGIN INSERT INTO \"notes_fts\" (\"rowid\", \"title\") VALUES (NEW.\"id\", NEW.\"title\"); END"
      )
      try tx.execute(
        "CREATE TRIGGER \"notes_gone\" AFTER DELETE ON \"notes\" BEGIN INSERT INTO \"notes_fts\" (\"notes_fts\", \"rowid\", \"title\") VALUES ('delete', OLD.\"id\", OLD.\"title\"); END"
      )
    }
    return db
  }

  private func found(_ term: String, in db: SQLiteDatabase) async throws -> [String] {
    try await db.read { tx in
      try tx.values(
        "SELECT \"notes\".\"title\" FROM \"notes_fts\" JOIN \"notes\" ON \"notes\".\"id\" = \"notes_fts\".\"rowid\" WHERE \"notes_fts\" MATCH \(term) ORDER BY \"notes\".\"id\""
      )
    }
  }

  @Test func anIndexKeptByTriggersFindsTheRowsThatAreThere() async throws {
    try await withScratch { folder in
      let db = try await freshDatabaseWithNotesIndex(folder)
      try await db.write { tx in
        #expect(try tx.insert("INSERT INTO \"notes\" (\"title\") VALUES ('Blue whale')") == 1)
        try tx.insert("INSERT INTO \"notes\" (\"title\") VALUES ('Café bleu')")
        try tx.insert("INSERT INTO \"notes\" (\"title\") VALUES ('A blue boat')")
      }
      #expect(try await found("BLUE", in: db) == ["Blue whale", "A blue boat"])
      #expect(try await found("cafe", in: db) == ["Café bleu"])
      let deleted = try await db.write { tx in
        try tx.execute("DELETE FROM \"notes\" WHERE \"id\" = \(1)")
      }
      #expect(deleted == 1)
      #expect(try await found("blue", in: db) == ["A blue boat"])
    }
  }

  @Test func totalChangesCountsTheRowsOfTheIndexsOwnTables() async throws {
    try await withScratch { folder in
      let db = try await freshDatabaseWithNotesIndex(folder)
      func totalChanges() async throws -> Int64 {
        try await db.write { tx in
          let total: Int64? = try tx.value("SELECT total_changes()")
          return try #require(total)
        }
      }
      let before = try await totalChanges()
      try await db.write { tx in
        _ = try tx.insert("INSERT INTO \"notes\" (\"title\") VALUES ('Blue whale')")
      }
      let changed = try await totalChanges() - before
      #expect(changed > 2, "one note and its index entry changed \(changed) rows, want more")
    }
  }

  @Test(arguments: [false, true])
  func aDeletedRowsWordsLeaveTheFileOnceTheIndexIsToldToDeleteSecurely(_ secure: Bool)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabaseWithNotesIndex(folder)
      try await db.write { tx in
        if secure {
          try tx.execute(
            "INSERT INTO \"notes_fts\" (\"notes_fts\", \"rank\") VALUES ('secure-delete', 1)")
        }
        try tx.insert("INSERT INTO \"notes\" (\"title\") VALUES ('zyxwvutsrq')")
        try tx.insert("INSERT INTO \"notes\" (\"title\") VALUES ('stays')")
      }
      try await db.write { tx in try tx.execute("DELETE FROM \"notes\" WHERE \"id\" = \(1)") }
      await db.close()
      let file = try Data(contentsOf: folder.appending(path: "test.db"))
      let holdsIt = file.range(of: Data("zyxwvutsrq".utf8)) != nil
      #expect(holdsIt != secure, "the file holds the deleted word: \(holdsIt)")
    }
  }
}
