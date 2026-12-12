import Foundation
import TestSupport
import Testing

@testable import OneDB

@Suite(.timeLimit(.minutes(1))) struct TransactionTests {
  @Test func aThrowEndsAReadAndItsConnectionServesTheNext() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      await #expect(throws: CancellationError.self) {
        try await db.read { _ in throw CancellationError() }
      }
      #expect(try await count(db) == 0)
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
      let vacuumed = Counter()
      let vacuum = Task {
        try await db.vacuum()
        vacuumed.add()
      }
      try await until { vacuumed.now == 1 }
      latch.release()
      try await read.value
      try await vacuum.value
    }
  }
}
