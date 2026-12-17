import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite(.timeLimit(.minutes(1))) struct TransactionTests {
  /// No test can make the checkpoint fail once VACUUM has committed: its words, by values.
  @Test func aCheckpointThatFailsAfterVacuumSaysTheRebuildWasCommitted() {
    let refused = SQLiteError.failed(
      SQLiteFailure(
        code: 10, extendedCode: 10, message: "disk I/O error", sql: "", step: .vacuumCheckpoint))
    #expect(
      refused.description
        == "SQLite failed (10): disk I/O error, in vacuum()'s copy of the rebuilt file from the log, after the rebuild was committed: a later write copies it"
    )
  }

  @Test func aThrowEndsAReadAndItsConnectionServesTheNext() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      await #expect(throws: CancellationError.self) {
        try await db.read { _ in throw CancellationError() }
      }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }

  /// The busy timeout here is longer than a test's patience, so a vacuum that waits is one that never came.
  @Test func aVacuumWaitsForNoReadUnderWay() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1, busyTimeout: .seconds(60))
      let latch = Latch()
      let read = Task {
        try await db.read { tx in
          _ = try tx.rows("SELECT \"x\" FROM \"t\"")
          try latch.hold()
        }
      }
      try await latch.waitEntered()
      // in the log after the read's snapshot: a checkpoint that copies it all waits for the read
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let vacuumsEnded = Counter()
      let vacuum = Task {
        // counted where it throws too: the wait below then ends, and `vacuum.value` throws what it threw
        defer { vacuumsEnded.add() }
        try await db.vacuum()
      }
      try await until(
        { vacuumsEnded.now == 1 },
        awaiting: "db.vacuum() to return or throw while the read held by the latch is under way")
      latch.release()
      try await read.value
      try await vacuum.value
    }
  }
}
