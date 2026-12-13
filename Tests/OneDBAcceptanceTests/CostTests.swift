import Foundation
import OneDB
import TestSupport
import Testing

@Suite struct CostTests {
  /// The log grows by each page written while it is shorter than the 1000 pages SQLite empties it at.
  @Test func thePagesCountedAreThoseTheLogGrewBy() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      func logSize() throws -> Int64 {
        let log = folder.appending(path: "test.db-wal").path
        let size = try FileManager.default.attributesOfItem(atPath: log)[.size] as? NSNumber
        return try #require(size).int64Value
      }
      let pageSize: Int64 = try await db.read { tx in try tx.value("PRAGMA page_size") ?? 0 }
      let pagesBefore = try await db.pagesWritten()
      let sizeBefore = try logSize()
      try await db.write { tx in
        for n in 1...5_000 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(n))") }
      }
      let pages = try await db.pagesWritten() - pagesBefore
      #expect(pages > 10, "5000 rows took \(pages) pages")
      #expect(pages * (pageSize + 24) == (try logSize()) - sizeBefore)
      _ = try await count(db)
      let afterARead = try await db.pagesWritten() - pagesBefore
      #expect(afterARead == pages, "a read and a count wrote \(afterARead - pages) pages")
    }
  }

  @Test func totalChangesReadInAWriteCountsEveryRowEarlierWritesChangedATriggersIncluded()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"log\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"logged\" AFTER INSERT ON \"t\" BEGIN INSERT INTO \"log\" (\"x\") VALUES (NEW.\"x\"); END"
        )
      }
      func rowsChanged() async throws -> Int64 {
        try await db.write { tx in try tx.value("SELECT total_changes()") ?? -1 }
      }
      let before = try await rowsChanged()
      let pagesBefore = try await db.pagesWritten()
      #expect(try await rowsChanged() == before)
      #expect(try await db.pagesWritten() == pagesBefore, "reading the count wrote pages")
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)") }
      #expect(try await rowsChanged() - before == 6)
      let ofAReader: Int64? = try await db.read { tx in try tx.value("SELECT total_changes()") }
      #expect(ofAReader == 0)
    }
  }
}
