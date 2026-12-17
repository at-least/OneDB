import Dispatch
import Foundation
import OneSQLite
import TestSupport
import Testing

extension TransactionTests {
  @Test func writesRunInTheOrderCalled() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let first = Latch()
      let holder = Task { try await db.write { _ in try first.hold() } }
      try await first.waitEntered()
      let order = CallOrder()
      let ran = Events()
      let calls = (1...6).map { n in
        Task(executorPreference: order) {
          try await db.write { tx in
            ran.add("\(n)")
            try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(n))")
          }
        }
      }
      await order.allCalled()
      first.release()
      try await holder.value
      for call in calls { try await call.value }
      #expect(
        ran.list == ["1", "2", "3", "4", "5", "6"],
        "six writes called in turn behind a write under way ran in the order \(ran.list)")
    }
  }

  @Test func aReadCalledBeforeCloseRunsThoughItStillWaitedItsTurn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let held = (0..<4).map { _ in Latch() }
      let holders = held.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      for latch in held { try await latch.waitEntered() }
      let order = CallOrder()
      let ended = DispatchSemaphore(value: 0)
      let waiting = Task(executorPreference: order) {
        defer { ended.signal() }
        return try await db.read { tx in try tx.rows("SELECT \"x\" FROM \"t\"").count }
      }
      await order.allCalled()
      let closing = Task { await db.close() }
      // a write, not a read: a read waits for the held readers
      try await untilCloseBegan(refusing: { try await db.write { _ in } })
      for latch in held { latch.release() }
      for holder in holders { try await holder.value }
      try await waitOffPool(
        for: ended,
        awaiting: "the end of the db.read called before close(), whose readers are released")
      #expect(try await waiting.value == 1, "the rows the read called before close() found")
      await closing.value
    }
  }

  @Test func aCallerCancelledWhileItsWriteWaitsItsTurnNeverRunsTheBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let first = Latch()
      let holder = Task { try await db.write { _ in try first.hold() } }
      try await first.waitEntered()
      let order = CallOrder()
      let ran = Counter()
      let ended = DispatchSemaphore(value: 0)
      let waiting = Task(executorPreference: order) {
        defer { ended.signal() }
        try await db.write { tx in
          ran.add()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        }
      }
      await order.allCalled()
      waiting.cancel()
      // the caller is told at once, while the write before it is still under way
      try await waitOffPool(
        for: ended, awaiting: "the end of the db.write cancelled while it waited its turn")
      await #expect(throws: CancellationError.self) { try await waiting.value }
      first.release()
      try await holder.value
      #expect(try await rowCountOfT(in: db) == 0)
      #expect(ran.now == 0, "the cancelled write's body ran \(ran.now) times, want 0")
    }
  }

  @Test func aCallerCancelledBeforeItsReadStartsNeverRunsTheBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let held = (0..<4).map { _ in Latch() }
      let holders = held.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      for latch in held { try await latch.waitEntered() }
      let order = CallOrder()
      let ran = Counter()
      let ended = DispatchSemaphore(value: 0)
      let waiting = Task(executorPreference: order) {
        defer { ended.signal() }
        return try await db.read { tx in
          ran.add()
          return try tx.rows("SELECT \"x\" FROM \"t\"").count
        }
      }
      await order.allCalled()
      waiting.cancel()
      // the caller is told at once, while every reader is still held
      try await waitOffPool(
        for: ended, awaiting: "the end of the db.read cancelled while it waited for a reader")
      await #expect(throws: CancellationError.self) { _ = try await waiting.value }
      for latch in held { latch.release() }
      for holder in holders { try await holder.value }
      // a read after them: had the cancelled one stayed queued, it ran before this one
      #expect(try await rowCountOfT(in: db) == 0)
      #expect(ran.now == 0, "the cancelled read's body ran \(ran.now) times, want 0")
    }
  }

  @Test func fourReadsRunSideBySide() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let inside = Counter()
      let held = (0..<4).map { _ in Latch() }
      let reads = held.map { latch in
        Task {
          try await db.read { _ in
            inside.add()
            try latch.hold()
          }
        }
      }
      for latch in held { try await latch.waitEntered() }
      #expect(inside.now == 4, "\(inside.now) reads were inside their bodies at once, want 4")
      for latch in held { latch.release() }
      for read in reads { try await read.value }
    }
  }

  /// Ten seconds: the busy timeout is fixed, and only another connection's lock held through it gives `busy`.
  @Test func aWriteThatWaitedTenSecondsForAnotherConnectionsLockIsBusyAndToldSo() async throws {
    try await withScratch { folder in
      let holding = try await freshDatabase(folder)
      let waiting = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .madeIfMissing)
      let held = Latch()
      let holder = Task { try await holding.write { _ in try held.hold() } }
      try await held.waitEntered()
      let refused = await #expect(throws: SQLiteError.self) {
        try await waiting.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      }
      held.release()
      try await holder.value
      guard case .busy(let failure) = refused else {
        Issue.record(
          "db.write, called while another connection's write was held for longer than the busy timeout, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.busy"
        )
        return
      }
      #expect(failure.code == 5, "the primary code is \(failure.code), want 5 (SQLITE_BUSY)")
      #expect(failure.step == .beginWrite, "the step is \(failure.step), want beginWrite")
      let words = refused?.description ?? ""
      #expect(
        words
          == "the write could not start (5): database is locked; another connection, of this process or another, held this file's write lock for the whole wait of 10 seconds: call again, or end that connection's transaction",
        "a write that waited out the lock says: \(words)")
      #expect(try await rowCountOfT(in: waiting) == 0, "the busy write's row is there")
      await waiting.close()
      await holding.close()
    }
  }

  @Test func aVacuumThatWaitedTenSecondsForAnotherConnectionsLockSaysItWasBusyInVacuum()
    async throws
  {
    try await withScratch { folder in
      let holding = try await freshDatabase(folder)
      let waiting = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .madeIfMissing)
      let held = Latch()
      let holder = Task {
        try await holding.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try held.hold()
        }
      }
      try await held.waitEntered()
      let refused = await #expect(throws: SQLiteError.self) { try await waiting.vacuum() }
      held.release()
      try await holder.value
      let words = refused?.description ?? ""
      #expect(
        words
          == "SQLite is busy (5): database is locked, in vacuum(); another connection held the lock for the whole wait of 10 seconds: call again, or end that connection's transaction",
        "a vacuum that waited out the lock says: \(words)")
      await waiting.close()
      await holding.close()
    }
  }

  @Test func aWriteCalledWhileCloseWaitsForAReadIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let reading = Latch()
      let read = Task { try await db.read { _ in try reading.hold() } }
      try await reading.waitEntered()
      let closing = Task { await db.close() }
      try await untilCloseBegan(refusing: {
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS \"x\"") }
      })
      await #expect(throws: SQLiteError.closed) {
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      }
      await #expect(throws: SQLiteError.closed) { try await db.vacuum() }
      reading.release()
      try await read.value
      await closing.value
      let reopened = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .madeIfMissing)
      #expect(
        try await rowCountOfT(in: reopened) == 0,
        "t has rows after the write refused while close() waited, want none of it written")
      await reopened.close()
    }
  }
}
