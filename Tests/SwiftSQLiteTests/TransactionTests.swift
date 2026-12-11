// Transactions: one writer at a time from BEGIN to COMMIT, a read's snapshot from its start, every seam a cancellation
// can cut, and no thread of Swift's cooperative pool held by SQLite. Each order is forced by latches, never by a sleep.
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import SwiftSQLite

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
          try latch.hold()
          let second: Int64? = try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"]
          return [first, second]
        }
      }
      try await latch.waitEntered()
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

  @Test func aCallerCancelledBeforeItsWriteNeverRunsTheBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ran = Counter()
      let started = DispatchSemaphore(value: 0)
      let go = DispatchSemaphore(value: 0)
      let task = Task {
        started.signal()
        _ = waited(go)  // the cancel lands before the write is called
        try await db.write { tx in
          ran.add()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        }
      }
      try await offPool(started)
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

  @Test func aWriteCancelledInsideItsBodyRunsToItsEndAndCommits() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let task = Task {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try latch.hold()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
          return "done"
        }
      }
      try await latch.waitEntered()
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

  @Test func aThrowEndsAReadAndItsConnectionServesTheNext() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      await #expect(throws: CancellationError.self) {
        try await db.read { _ in throw CancellationError() }
      }
      #expect(try await count(db) == 0)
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
        // in the caller's words: it wrote no COMMIT
        let words = SQLiteError.constraint(failure).description
        #expect(words.hasPrefix("SQLite refused the commit of this write by a constraint (787)"))
        #expect(!words.contains("`COMMIT`"))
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
      let next: SQL = "INSERT INTO \"t\" (\"x\") VALUES (2)"
      await #expect(throws: SQLiteError.rolledBack(sql: next.text)) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          do { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (9)") } catch {}
          try tx.execute(next)
        }
      }
      #expect(try await count(db) == 0)
    }
  }

  @Test func aBodyThatSwallowsTheRollbackAndReturnsIsToldNothingWasCommitted() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TRIGGER \"no9\" BEFORE INSERT ON \"t\" WHEN NEW.\"x\" = 9 BEGIN SELECT RAISE(ROLLBACK, 'no 9'); END"
        )
      }
      await #expect(throws: SQLiteError.rolledBack(sql: "COMMIT")) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          do { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (9)") } catch {}
        }
      }
      #expect(try await count(db) == 0)
    }
  }

  // MARK: a write without foreign keys

  /// A parent with one row, and a child row whose reference deletes it with its parent.
  func family(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      try tx.execute("CREATE TABLE \"parents\" (\"id\" INTEGER PRIMARY KEY) STRICT")
      try tx.execute(
        "CREATE TABLE \"children\" (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER NOT NULL REFERENCES \"parents\"(\"id\") ON DELETE CASCADE) STRICT"
      )
      try tx.execute("INSERT INTO \"parents\" (\"id\") VALUES (1)")
      try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (10, 1)")
    }
    return db
  }

  /// The rebuild of `parents` with a column more, as a migration writes it.
  @Sendable func rebuildParents(_ tx: SQLiteWriteTx, copying: Bool) throws {
    try tx.execute(
      "CREATE TABLE \"parents_new\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT) STRICT")
    if copying {
      try tx.execute("INSERT INTO \"parents_new\" (\"id\") SELECT \"id\" FROM \"parents\"")
    }
    try tx.execute("DROP TABLE \"parents\"")
    try tx.execute("ALTER TABLE \"parents_new\" RENAME TO \"parents\"")
  }

  func children(_ db: SQLiteDatabase) async throws -> [Int64] {
    try await db.read { tx in
      try tx.rows("SELECT \"id\" FROM \"children\" ORDER BY \"id\"").map { try $0["id"] }
    }
  }

  @Test func aTableOthersReferenceIsRebuiltWithoutForeignKeysAndItsChildrenStay() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: true) }
      #expect(try await children(db) == [10])
      // the child refers to the rebuilt table, and the reference is enforced again
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (11, 2)")
        }
      }
      if case .constraint = refused {} else { Issue.record("\(String(describing: refused))") }
      try await db.write { tx in try tx.execute("DELETE FROM \"parents\" WHERE \"id\" = 1") }
      #expect(try await children(db) == [])
    }
  }

  @Test func theSameRebuildInAnOrdinaryWriteDeletesTheChildren() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        try tx.execute("PRAGMA defer_foreign_keys = ON")
        try rebuildParents(tx, copying: true)
      }
      // why the other write exists: the DROP ran the child's ON DELETE CASCADE
      #expect(try await children(db) == [])
    }
  }

  /// The package's own PRAGMA that turns enforcement off and on is a kept statement: it must act each time it runs.
  @Test func aSecondRebuildWithoutForeignKeysKeepsTheChildrenToo() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"owners\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "CREATE TABLE \"owned\" (\"owner\" INTEGER NOT NULL REFERENCES \"owners\" (\"id\") ON DELETE CASCADE) STRICT"
        )
        try tx.execute("INSERT INTO \"owners\" (\"id\") VALUES (1)")
        try tx.execute("INSERT INTO \"owned\" (\"owner\") VALUES (1)")
      }
      for _ in 0..<2 {
        try await db.writeWithoutForeignKeys { tx in
          try tx.execute("CREATE TABLE \"owners_new\" (\"id\" INTEGER PRIMARY KEY) STRICT")
          try tx.execute("INSERT INTO \"owners_new\" (\"id\") SELECT \"id\" FROM \"owners\"")
          try tx.execute("DROP TABLE \"owners\"")
          try tx.execute("ALTER TABLE \"owners_new\" RENAME TO \"owners\"")
        }
        let owned: Int64? = try await db.read { tx in
          try tx.row("SELECT count(*) AS \"n\" FROM \"owned\"")?["n"]
        }
        #expect(owned == 1)
        let refused = await #expect(throws: SQLiteError.self) {
          try await db.write { tx in try tx.execute("INSERT INTO \"owned\" (\"owner\") VALUES (9)")
          }
        }
        guard case .constraint = refused else {
          Issue.record("\(String(describing: refused))")
          return
        }
      }
    }
  }

  /// SQLite decides while parsing whether RESTRICT acts at once, by the flag as it stands then: a statement kept
  /// from a write that deferred must not defer in the next, nor one kept from before refuse at once in one that does.
  @Test func aStatementKeptUnderDeferredForeignKeysIsNotUsedWithoutThemNorTheOtherWay() async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let emptying: SQL = "DELETE FROM \"nodes\" WHERE \"id\" >= \(0)"
      @Sendable func fill(_ tx: SQLiteWriteTx) throws {
        try tx.execute("INSERT INTO \"nodes\" (\"id\", \"parent\") VALUES (1, NULL), (2, 1)")
      }
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"nodes\" (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER REFERENCES \"nodes\" (\"id\") ON DELETE RESTRICT) STRICT"
        )
        try fill(tx)
      }
      let refusedAtOnce = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(emptying) }
      }
      guard case .constraint = refusedAtOnce else {
        Issue.record("\(String(describing: refusedAtOnce))")
        return
      }
      // kept from the write above, where it refused at once: deferred here, it must wait for the commit
      try await db.write { tx in
        try tx.execute("PRAGMA defer_foreign_keys = ON")
        try tx.execute(emptying)
        try fill(tx)
      }
      // kept from the write above, where it deferred: here it must refuse at once again
      let refusedAgain = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(emptying) }
      }
      guard case .constraint = refusedAgain else {
        Issue.record("\(String(describing: refusedAgain))")
        return
      }
      // and the same a second time round
      try await db.write { tx in
        try tx.execute("PRAGMA defer_foreign_keys = ON")
        try tx.execute(emptying)
        try fill(tx)
      }
      await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(emptying) }
      }
    }
  }

  /// After a large deletion the file keeps its size until it is rebuilt; a body cannot do that, and is told who can.
  @Test func vacuumGivesBackTheSpaceOfDeletedRowsAndKeepsTheRest() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      func size() throws -> Int64 {
        try #require(try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)
          .int64Value
      }
      // filled, emptied and closed: the log is copied into the file and gone, as after a long run
      do {
        let filled = try await freshDatabase(folder)
        try await filled.write { tx in
          try tx.execute(
            "CREATE TABLE \"big\" (\"id\" INTEGER PRIMARY KEY, \"body\" TEXT NOT NULL) STRICT")
          let body = String(repeating: "x", count: 4000)
          for _ in 0..<500 { try tx.execute("INSERT INTO \"big\" (\"body\") VALUES (\(body))") }
        }
        try await filled.write { tx in try tx.execute("DELETE FROM \"big\" WHERE \"id\" > 3") }
      }
      try await until { !FileManager.default.fileExists(atPath: path + "-wal") }
      #expect(try size() > 1_000_000)
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("VACUUM") }
      }
      #expect(refused?.description.hasSuffix("; call db.vacuum() outside any write") == true)
      try await db.vacuum()
      let rebuilt = try size()
      #expect(rebuilt < 100_000, "the file still holds the deleted rows' pages: \(rebuilt) bytes")
      let kept: [Int64] = try await db.read { tx in
        try tx.rows("SELECT \"id\" FROM \"big\" ORDER BY \"id\"").map { try $0["id"] }
      }
      #expect(kept == [1, 2, 3])
      // the writer goes on as before, its kept statements good
      try await db.write { tx in try tx.execute("INSERT INTO \"big\" (\"body\") VALUES ('y')") }
      let after: Int64? = try await db.read { tx in
        try tx.row("SELECT count(*) AS \"n\" FROM \"big\"")?["n"]
      }
      #expect(after == 4)
    }
  }

  /// A read under way keeps the log from being copied whole; a vacuum that waited for it would hold every write
  /// behind it. The busy timeout here is longer than a test's patience, so a vacuum that waits is one that never came.
  @Test func aVacuumWaitsForNoReadAndRunsAgain() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, busyTimeout: .seconds(60))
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

  /// A reference SQLite cannot check (its parent column is no key) fails the check before the commit, and the error
  /// names that check, not a statement the caller never wrote.
  @Test func aReferenceThatCannotBeCheckedIsNamedAsTheChecksFailure() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in
          try tx.execute("CREATE TABLE \"p\" (\"a\" INTEGER) STRICT")
          try tx.execute("CREATE TABLE \"c\" (\"a\" INTEGER REFERENCES \"p\" (\"a\")) STRICT")
          try tx.execute("INSERT INTO \"c\" (\"a\") VALUES (1)")
        }
      }
      guard case .failed(let failure) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(failure.sql == "the check of every foreign key before the commit")
      #expect(failure.message.contains("foreign key mismatch"))
    }
  }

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
      if case .constraint = refused {} else { Issue.record("\(String(describing: refused))") }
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
