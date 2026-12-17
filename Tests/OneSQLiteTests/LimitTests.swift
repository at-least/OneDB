import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite(.timeLimit(.minutes(1))) struct LimitTests {
  /// One reader, so the read after the limited one runs on its connection.
  @Test func aReaderStoppedAtALimitServesTheNextRead() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      let limit = Duration.seconds(2)
      await #expect(throws: SQLiteError.timedOut(sql: longCount.text, limit: limit)) {
        try await db.read(within: limit) { tx in try tx.rows(longCount).count }
      }
      // written since: the stopped read's snapshot is gone too
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

  private func interrupting<T>(_ limit: ReadLimit, while body: () throws -> T) async throws -> T {
    let done = Counter()
    let interrupted = DispatchSemaphore(value: 0)
    let thread = Thread {
      while done.now == 0 {
        limit.interrupt()
        interrupted.signal()
      }
    }
    defer { done.add() }
    thread.start()
    try await waitOffPool(
      for: interrupted,
      awaiting: "the thread interrupting(_:while:) started to call interrupt() on its ReadLimit")
    return try body()
  }

  /// The limit itself is far off, so only an interrupt that reached the count ends it.
  @Test func aCountOfAWholeTableOneStepInSQLiteIsStopped() async throws {
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "t.db").path, file: .madeIfMissing, busyTimeout: .seconds(1)
      )
      defer { connection.close() }
      for sql in [
        "CREATE TABLE \"pages\" (\"b\" BLOB NOT NULL) STRICT",
        "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 4000) INSERT INTO \"pages\" SELECT zeroblob(3000) FROM \"c\"",
      ] { _ = try connection.execute(sql, binding: [], pieces: [sql]) }
      let limit = ReadLimit(.seconds(3600))
      let counting = "SELECT count(*) AS \"n\" FROM \"pages\""
      await #expect(throws: SQLiteError.timedOut(sql: counting, limit: limit.duration)) {
        try await interrupting(limit) {
          try connection.limited(to: limit) {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
              _ = try connection.rows(
                counting, binding: [], pieces: [counting], readOnly: true,
                atMostOne: true,
                oneColumn: true)
            }
          }
        }
      }
    }
  }

  @Test func anInterruptThatComesAfterItsBodyEndedStopsNoLaterStatement() async throws {
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "t.db").path, file: .madeIfMissing, busyTimeout: .seconds(1)
      )
      defer { connection.close() }
      let limit = ReadLimit(.seconds(3600))
      try connection.limited(to: limit) {}
      let counting =
        "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 1000000) SELECT count(*) AS \"n\" FROM \"c\""
      let counted: Int64 = try await interrupting(limit) {
        try connection.rows(
          counting, binding: [], pieces: [counting], readOnly: true,
          atMostOne: true,
          oneColumn: true)[0]["n"]
      }
      #expect(counted == 1_000_000)
    }
  }
}
