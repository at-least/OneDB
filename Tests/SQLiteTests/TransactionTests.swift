// Transactions, where a test needs the count of calls queued or a reader count of its own: writes in the order called,
// a call cancelled while it waits, a read's connection after a throw, a vacuum beside a read, and no thread of Swift's
// cooperative pool held by SQLite. Each order is forced by latches, never by a sleep.
import Dispatch
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import SQLite

@Suite(.timeLimit(.minutes(1))) struct TransactionTests {
  /// Each write is called once the one before it waits in the queue: an order, not a race.
  @Test func writesRunOneAtATimeInTheOrderCalled() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let events = Events()
      let latch = Latch()
      let first = Task {
        try await db.write { _ in
          events.add("1 begins")
          try latch.hold()
          events.add("1 ends")
        }
      }
      try await latch.waitEntered()
      var queued: [Task<Void, any Error>] = []
      for n in 2...4 {
        queued.append(
          Task {
            try await db.write { _ in
              events.add("\(n) begins")
              events.add("\(n) ends")
            }
          })
        try await until { db.queuedWrites == n - 1 }
      }
      latch.release()
      try await first.value
      for write in queued { try await write.value }
      #expect(
        events.list == [
          "1 begins", "1 ends", "2 begins", "2 ends", "3 begins", "3 ends", "4 begins", "4 ends",
        ])
    }
  }

  // MARK: cancellation, at each seam

  @Test func aWriteCancelledWhileQueuedNeverRunsAndTheNextOneDoes() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let ran = Counter()
      let holder = Task {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try latch.hold()
        }
      }
      try await latch.waitEntered()
      let queued = Task {
        try await db.write { tx in
          ran.add()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        }
      }
      try await until { db.queuedWrites > 0 }
      // the queued write's caller resumes at its cancel, while the holder still holds the writer
      queued.cancel()
      await #expect(throws: CancellationError.self) { try await queued.value }
      latch.release()
      try await holder.value
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(ran.now == 0)
      #expect(
        try await db.read { tx in
          try tx.rows("SELECT \"x\" FROM \"t\"").map { try $0["x"] as Int64 }
        } == [1, 3])
    }
  }
  @Test func aThrowEndsAReadAndItsConnectionServesTheNext() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      await #expect(throws: CancellationError.self) {
        try await db.read { _ in throw CancellationError() }
      }
      #expect(try await count(db) == 0)
    }
  }

  /// A read under way keeps the log from being copied whole; a vacuum that waited for it would hold every write
  /// behind it. The busy timeout here is longer than a test's patience, so a vacuum that waits is one that never came.
  @Test func aVacuumWaitsForNoReadAndRunsAgain() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 2, busyTimeout: .seconds(60))
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let latch = Latch()
      let read = Task {
        try await db.read { tx in
          let first: Int64? = try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"]
          try latch.hold()
          return first
        }
      }
      try await latch.waitEntered()
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      let events = Events()
      let vacuum = Task {
        try await db.vacuum()
        events.add("vacuumed")
      }
      try await until { events.list == ["vacuumed"] }
      try await vacuum.value
      latch.release()
      #expect(try await read.value == 1)
      // its own statements are kept ones: they act each time
      try await db.vacuum()
      try await db.vacuum()
      #expect(try await count(db) == 2)
    }
  }

  // MARK: the cooperative pool

  /// More bodies than Swift's cooperative pool has threads are held inside SQLite's lanes at once, and an unrelated
  /// task still runs: a body never occupies a thread of the pool (run inline on the caller's thread, they would
  /// take every one and the unrelated task would never start; the time limit fails it).
  @Test func heldBodiesOccupyNoThreadOfTheCooperativePool() async throws {
    try await withScratch { folder in
      let width = ProcessInfo.processInfo.activeProcessorCount
      let db = try await freshDatabase(folder, readers: width + 2)
      let latches = (0..<width + 3).map { _ in Latch() }
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await db.write { _ in try latches[0].hold() } }
        for latch in latches.dropFirst() {
          group.addTask { try await db.read { _ in try latch.hold() } }
        }
        for latch in latches { try await latch.waitEntered() }
        // every body is held now; an unrelated task, on the pool, still finishes
        let unrelated = await Task.detached { (0..<1000).reduce(0, +) }.value
        #expect(unrelated == 499_500)
        for latch in latches { latch.release() }
        try await group.waitForAll()
      }
    }
  }
}
