// Transactions: one writer at a time from BEGIN to COMMIT, a read's snapshot from its start, every seam a cancellation
// can cut, and no thread of Swift's cooperative pool held by SQLite. Each order is forced by latches, never by a sleep.
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import SwiftSQLite

@Suite struct TransactionTests {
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
          latch.hold()
          events.add("A throws")
          throw CancellationError()
        }
      }
      await latch.waitEntered()
      let queued = DispatchSemaphore(value: 0)
      let b = Task {
        queued.signal()
        try await db.write { tx in
          events.add("B begins")
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        }
        events.add("B committed")
      }
      await offPool(queued)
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

  @Test(arguments: [false, true]) func aCommitDuringAReadIsNotSeen(afterFirstSelect: Bool)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let read = Task {
        try await db.read { tx in
          let first: Int64? =
            afterFirstSelect ? try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"] : nil
          latch.hold()
          let second: Int64? = try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"]
          return [first, second]
        }
      }
      await latch.waitEntered()
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      latch.release()
      #expect(try await read.value == [afterFirstSelect ? 0 : nil, 0])
      #expect(try await count(db) == 1)
    }
  }

  /// Reads run side by side: each of two reads waits inside its body for the other to enter.
  @Test func readsRunSideBySide() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 2)
      let one = DispatchSemaphore(value: 0)
      let two = DispatchSemaphore(value: 0)
      async let a: Void = db.read { _ in
        one.signal()
        two.wait()
      }
      async let b: Void = db.read { _ in
        two.signal()
        one.wait()
      }
      _ = try await (a, b)
    }
  }

  // MARK: cancellation, at each seam

  @Test func aCallerCancelledBeforeItsWriteNeverRunsTheBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ran = Counter()
      let started = DispatchSemaphore(value: 0)
      let go = DispatchSemaphore(value: 0)
      let task = Task {
        started.signal()
        go.wait()  // the cancel lands before the write is called
        try await db.write { tx in
          ran.add()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        }
      }
      await offPool(started)
      task.cancel()
      go.signal()
      await #expect(throws: CancellationError.self) { try await task.value }
      #expect(ran.now == 0)
      #expect(try await count(db) == 0)
    }
  }

  @Test func aWriteCancelledWhileQueuedNeverRunsAndTheNextOneDoes() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let ran = Counter()
      let holder = Task {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          latch.hold()
        }
      }
      await latch.waitEntered()
      let queued = Task {
        try await db.write { tx in
          ran.add()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        }
      }
      while db.queuedWrites == 0 { await Task.yield() }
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

  @Test func aWriteCancelledInsideItsBodyRunsToItsEndAndCommits() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let task = Task {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          latch.hold()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
          return "done"
        }
      }
      await latch.waitEntered()
      task.cancel()
      latch.release()
      #expect(
        try await task.value == "done", "a write that committed is reported, never as cancelled")
      #expect(try await count(db) == 2)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await count(db) == 3)
    }
  }

  @Test func aReadCancelledWhileQueuedNeverRunsAndItsConnectionServesTheNext() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      let latch = Latch()
      let ran = Counter()
      let holder = Task { try await db.read { _ in latch.hold() } }
      await latch.waitEntered()
      let queued = Task { try await db.read { _ in ran.add() } }
      while db.queuedReads == 0 { await Task.yield() }
      queued.cancel()
      await #expect(throws: CancellationError.self) { try await queued.value }
      latch.release()
      try await holder.value
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await count(db) == 1, "the one reader is out of its snapshot")
      #expect(ran.now == 0)
    }
  }

  @Test func aThrowEndsTheTransactionAndTheNextWriteRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: CancellationError.self) {
        try await db.write { _ in throw CancellationError() }
      }
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await count(db) == 1)
    }
  }

  /// A deferred foreign key fails the COMMIT itself, which leaves SQLite's transaction open: it is rolled back.
  @Test func aCommitThatFailsIsRolledBack() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\"(\"id\") DEFERRABLE INITIALLY DEFERRED) STRICT"
        )
      }
      do {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try tx.execute("INSERT INTO \"c\" (\"p\") VALUES (9)")
        }
        Issue.record("committed a dangling reference")
      } catch SQLiteError.constraint(let failure) {
        #expect(failure.sql == "COMMIT")
      }
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      #expect(
        try await db.read { tx in
          try tx.rows("SELECT \"x\" FROM \"t\"").map { try $0["x"] as Int64 }
        } == [2])
    }
  }

  /// A trigger's RAISE(ROLLBACK) ends SQLite's transaction under the body: a body that catches the error and goes on
  /// is refused, not left writing in autocommit.
  @Test func aTransactionSQLiteRolledBackRefusesWhatFollows() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TRIGGER \"no9\" BEFORE INSERT ON \"t\" WHEN NEW.\"x\" = 9 BEGIN SELECT RAISE(ROLLBACK, 'no 9'); END"
        )
      }
      let next = "INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.rolledBack(sql: next)) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          do { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (9)") } catch {}
          try tx.execute(next)
        }
      }
      #expect(try await count(db) == 0)
    }
  }

  @Test func aTransactionValueUsedAfterItsBodyIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      nonisolated(unsafe) var kept: SQLiteWriteTx?
      try await db.write { tx in kept = tx }
      #expect(throws: SQLiteError.transactionEnded) {
        try kept?.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      #expect(try await count(db) == 0)
    }
  }

  @Test func aSavepointKeepsOrUndoesItsPart() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.savepoint {
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
          return .undo
        }
        try tx.savepoint {
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)")
          try tx.savepoint {
            try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (4)")
            return .undo
          }
          return .keep
        }
        do {
          try tx.savepoint {
            try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (5)")
            throw CancellationError()
          }
        } catch {}
      }
      #expect(
        try await db.read { tx in
          try tx.rows("SELECT \"x\" FROM \"t\" ORDER BY \"x\"").map { try $0["x"] as Int64 }
        } == [1, 3])
    }
  }

  // MARK: the cooperative pool

  /// More bodies than Swift's cooperative pool has threads are held inside SQLite's lanes at once, and an unrelated
  /// task still runs: a body never occupies a thread of the pool (run inline on the caller's thread, they would
  /// take every one and the unrelated task would never start; the time limit fails it).
  @Test(.timeLimit(.minutes(1))) func heldBodiesOccupyNoThreadOfTheCooperativePool() async throws {
    try await withScratch { folder in
      let width = ProcessInfo.processInfo.activeProcessorCount
      let db = try await freshDatabase(folder, readers: width + 2)
      let latches = (0..<width + 3).map { _ in Latch() }
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await db.write { _ in latches[0].hold() } }
        for latch in latches.dropFirst() {
          group.addTask { try await db.read { _ in latch.hold() } }
        }
        for latch in latches { await latch.waitEntered() }
        // every body is held now; an unrelated task, on the pool, still finishes
        let unrelated = await Task.detached { (0..<1000).reduce(0, +) }.value
        #expect(unrelated == 499_500)
        for latch in latches { latch.release() }
        try await group.waitForAll()
      }
    }
  }
}
