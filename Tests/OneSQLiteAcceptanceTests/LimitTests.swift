import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct LimitTests {
  /// Long enough that a body starts within it while the compilers of CompileTests run beside.
  private let limit = Duration.seconds(5)

  @Test func aStatementRunningPastTheLimitIsStopped() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.timedOut(sql: longCount.text, limit: limit)) {
        try await db.read(within: limit) { tx in try tx.rows(longCount).count }
      }
    }
  }

  @Test func manyShortStatementsAreStoppedAtTheLimitOfTheirBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let stopped = await #expect(throws: SQLiteError.self) {
        try await db.read(within: limit) { tx in
          let started = ContinuousClock.now
          var n = 0
          while ContinuousClock.now - started < limit * 3 {
            n += 1
            _ = try tx.rows("SELECT \(literal: n) AS \"x\"")
          }
        }
      }
      guard case .timedOut(sql: .some, limit: limit) = stopped else {
        Issue.record(
          "db.read(within: \(limit)) of a body that runs short statements for three times as long threw \(stopped.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.timedOut with that limit and the sql of one of them"
        )
        return
      }
    }
  }

  @Test func aBodyThatCatchesTheStopReadsNothingMoreAndItsCallerIsTold() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let stopped = SQLiteError.timedOut(sql: longCount.text, limit: limit)
      await #expect(throws: stopped) {
        try await db.read(within: limit) { tx in
          #expect(throws: stopped) { try tx.rows(longCount) }
          #expect(throws: stopped) { try tx.rows("SELECT 1 AS \"x\"") }
          #expect(throws: stopped) { try tx.prepare("SELECT 1 AS \"x\"") }
        }
      }
    }
  }

  @Test func theErrorABodyThrowsInPlaceOfTheStopReachesItsCaller() async throws {
    struct AskForLess: Error {}
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: AskForLess.self) {
        try await db.read(within: limit) { tx in
          do { _ = try tx.rows(longCount) } catch SQLiteError.timedOut { throw AskForLess() }
        }
      }
    }
  }

  @Test func aShortStatementCalledAfterTheLimitIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let late: SQL = "SELECT 1 AS \"x\""
      await #expect(throws: SQLiteError.timedOut(sql: late.text, limit: limit)) {
        try await db.read(within: limit) { tx in
          let deadline = ContinuousClock.now + limit
          while ContinuousClock.now < deadline {}
          return try tx.rows(late).count
        }
      }
    }
  }

  @Test func aBodyThatReadAllItAskedForReturnsItThoughItsOwnCodeOutlastsTheLimit() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let found = try await db.read(within: limit) { tx in
        let rows = try tx.rows("SELECT 1 AS \"x\"").count
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {}
        return rows
      }
      #expect(found == 1)
    }
  }

  @Test func aReadThatWaitsItsWholeLimitForAReaderIsToldWhileTheReadersAreHeld() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let held = (0..<4).map { _ in Latch() }
      let holders = held.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      for latch in held { try await latch.waitEntered() }
      let ran = Counter()
      let ended = DispatchSemaphore(value: 0)
      let waiting = Task {
        defer { ended.signal() }
        try await db.read(within: limit) { _ in ran.add() }
      }
      try await waitOffPool(
        for: ended,
        awaiting: "the end of db.read(within: \(limit)) called while all four readers are held")
      await #expect(throws: SQLiteError.timedOut(sql: nil, limit: limit)) {
        try await waiting.value
      }
      for latch in held { latch.release() }
      for holder in holders { try await holder.value }
      // a read after them: had the refused one stayed queued, it ran before this one
      #expect(try await rowCountOfT(in: db) == 0)
      #expect(ran.now == 0, "the refused read's body ran \(ran.now) times, want 0")
    }
  }

  @Test func aReadWhoseLimitIsSpentAtTheCallNeverRunsItsBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ran = Counter()
      await #expect(throws: SQLiteError.timedOut(sql: nil, limit: .zero)) {
        try await db.read(within: .zero) { _ in ran.add() }
      }
      #expect(ran.now == 0, "its body ran \(ran.now) times, want 0")
    }
  }

  @Test(arguments: [Duration.seconds(Int64.max), .seconds(Int64.min)])
  func aLimitOfAnyLengthIsTaken(_ extreme: Duration) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      if extreme > .zero {
        #expect(
          try await db.read(within: extreme) { tx in try tx.rows("SELECT 1 AS \"x\"").count } == 1)
      } else {
        await #expect(throws: SQLiteError.timedOut(sql: nil, limit: extreme)) {
          try await db.read(within: extreme) { _ in }
        }
      }
    }
  }

  @Test func aLimitedReadCalledAfterCloseIsToldTheDatabaseIsClosed() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await db.close()
      await #expect(throws: SQLiteError.closed) {
        try await db.read(within: .seconds(60)) { _ in }
      }
    }
  }
}
