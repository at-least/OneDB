// Transactions: one writer at a time from BEGIN to COMMIT, a read's snapshot from its start, every seam a cancellation
// can cut, and no thread of Swift's cooperative pool held by SQLite. Each order is forced by latches, never by a sleep.
import Dispatch
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import SQLite

@Suite(.timeLimit(.minutes(1))) struct TransactionTests {
  /// The trial's hazard: with an actor alone a second write began inside the first and an insert reported done was
  /// rolled back with it. Here B waits for A's whole transaction.
  @Test func aSecondWriteBeginsOnlyAfterTheFirstEnds() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let events = Events()
      let latch = Latch()
      let a = Task {
        try await db.write { tx in
          events.add("A begins")
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try latch.hold()
          events.add("A throws")
          throw CancellationError()
        }
      }
      try await latch.waitEntered()
      let b = Task {
        try await db.write { tx in
          events.add("B begins")
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        }
        events.add("B committed")
      }
      // B waits behind A before A is let go: an order, not a race
      try await until { db.queuedWrites > 0 }
      latch.release()
      await #expect(throws: CancellationError.self) { try await a.value }
      try await b.value
      #expect(events.list == ["A begins", "A throws", "B begins", "B committed"])
      #expect(
        try await db.read { tx in
          try tx.rows("SELECT \"x\" FROM \"t\"").map { try $0["x"] as Int64 }
        } == [2])
    }
  }

  /// Reads run side by side: each of two reads waits inside its body for the other to enter.
  @Test func readsRunSideBySide() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 2)
      let one = DispatchSemaphore(value: 0)
      let two = DispatchSemaphore(value: 0)
      async let a = db.read { _ in
        one.signal()
        return waited(two)
      }
      async let b = db.read { _ in
        two.signal()
        return waited(one)
      }
      #expect(try await [a, b] == [true, true], "each read saw the other inside its body")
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

  @Test func aReadCancelledWhileQueuedNeverRunsAndItsConnectionServesTheNext() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      let latch = Latch()
      let ran = Counter()
      let holder = Task { try await db.read { _ in try latch.hold() } }
      try await latch.waitEntered()
      let queued = Task { try await db.read { _ in ran.add() } }
      try await until { db.queuedReads > 0 }
      queued.cancel()
      await #expect(throws: CancellationError.self) { try await queued.value }
      latch.release()
      try await holder.value
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await count(db) == 1, "the one reader is out of its snapshot")
      #expect(ran.now == 0)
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

  // MARK: a write without foreign keys

  @Test func aRebuildThatLeavesARowReferringToNothingIsRolledBackAndNamesIt() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      let left = SQLiteForeignKeyViolation(table: "children", rowID: 10, parent: "parents")
      await #expect(throws: SQLiteError.foreignKeyViolations([left])) {
        try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }
      }
      #expect(try await children(db) == [10])
      let names = try await db.read { tx in
        try tx.rows("SELECT \"name\" FROM pragma_table_info('parents')").map {
          try $0["name"] as String
        }
      }
      #expect(names == ["id"], "the rebuild was rolled back whole")
      // enforced again after the throw
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (11, 2)")
        }
      }
      if case .constraint = refused {
      } else {
        Issue.record(
          "the insert of a child whose parent is not there threw \(String(describing: refused)), want .constraint"
        )
      }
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
