import Dispatch
import Foundation
import OneSQLite
import Synchronization
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct TransactionTests {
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
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

  @Test func aCallerCancelledBeforeItsWriteNeverRunsTheBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ran = Counter()
      let started = DispatchSemaphore(value: 0)
      let go = DispatchSemaphore(value: 0)
      let task = Task {
        started.signal()
        // the cancel lands before the write is called
        try waitFor(go, awaiting: "the test to cancel this task, which then calls db.write")
        try await db.write { tx in
          ran.add()
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        }
      }
      try await waitOffPool(for: started, awaiting: "the task that is to call db.write to start")
      task.cancel()
      go.signal()
      await #expect(throws: CancellationError.self) { try await task.value }
      #expect(ran.now == 0)
      #expect(try await rowCountOfT(in: db) == 0)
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
      #expect(try await rowCountOfT(in: db) == 2)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await rowCountOfT(in: db) == 3)
    }
  }

  @Test func aThrowEndsTheTransactionAndTheNextWriteRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: CancellationError.self) {
        try await db.write { _ in throw CancellationError() }
      }
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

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
        Issue.record(
          "db.write of a row whose DEFERRED foreign key refers to no row threw nothing, want SQLiteError.constraint at its commit"
        )
      } catch SQLiteError.constraint(let failure) {
        #expect(failure.step == .commit)
        #expect(failure.sql == "")
        let words = SQLiteError.constraint(failure).description
        #expect(words.hasPrefix("SQLite refused the commit of this write by a constraint (787)"))
        #expect(
          words.hasSuffix(
            "insert the row referred to, or delete the row that refers, before the body returns"),
          "it says: \(words)")
        #expect(!words.contains("`COMMIT`"))
      }
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      #expect(
        try await db.read { tx in
          try tx.rows("SELECT \"x\" FROM \"t\"").map { try $0["x"] as Int64 }
        } == [2])
    }
  }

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
      #expect(try await rowCountOfT(in: db) == 0)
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
      await #expect(throws: SQLiteError.rolledBack(sql: nil)) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          do { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (9)") } catch {}
        }
      }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }

  @Test func aTableOthersReferenceIsRebuiltWithoutForeignKeysAndItsChildrenStay() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: true) }
      #expect(try await childIDs(in: db) == [10])
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (11, 2)")
        }
      }
      if case .constraint = refused {
      } else {
        Issue.record(
          "the INSERT of a row in children whose parent, 2, is not there threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint: foreign keys enforced again after writeWithoutForeignKeys"
        )
      }
      try await db.write { tx in try tx.execute("DELETE FROM \"parents\" WHERE \"id\" = 1") }
      #expect(try await childIDs(in: db) == [])
    }
  }

  @Test func theSameRebuildInAnOrdinaryWriteDeletesTheChildren() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        try rebuildParents(tx, copying: true)
      }
      #expect(try await childIDs(in: db) == [])
    }
  }

  /// A second time: the PRAGMA that turns enforcement off and on is a kept statement.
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
          Issue.record(
            "the INSERT of a row in owned whose owner, 9, is not there threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint: foreign keys enforced again after writeWithoutForeignKeys"
          )
          return
        }
      }
    }
  }

  @Test func vacuumGivesBackTheSpaceOfDeletedRowsAndKeepsTheRest() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      func size() throws -> Int64 {
        try #require(try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)
          .int64Value
      }
      let filled = try await freshDatabase(folder)
      try await filled.write { tx in
        try tx.execute(
          "CREATE TABLE \"big\" (\"id\" INTEGER PRIMARY KEY, \"body\" TEXT NOT NULL) STRICT")
        let body = String(repeating: "x", count: 4000)
        for _ in 0..<500 { try tx.execute("INSERT INTO \"big\" (\"body\") VALUES (\(body))") }
      }
      try await filled.write { tx in try tx.execute("DELETE FROM \"big\" WHERE \"id\" > 3") }
      await filled.close()
      #expect(try size() > 1_000_000)
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("VACUUM") }
      }
      #expect(refused?.description.hasSuffix("; call db.vacuum() outside any write") == true)
      #expect(
        try await db.vacuum(),
        "db.vacuum() returned false with no read under way, want true: the file has its new size")
      let rebuilt = try size()
      #expect(rebuilt < 100_000, "the file still holds the deleted rows' pages: \(rebuilt) bytes")
      let kept: [Int64] = try await db.read { tx in
        try tx.rows("SELECT \"id\" FROM \"big\" ORDER BY \"id\"").map { try $0["id"] }
      }
      #expect(kept == [1, 2, 3])
      try await db.write { tx in try tx.execute("INSERT INTO \"big\" (\"body\") VALUES ('y')") }
      let after: Int64? = try await db.read { tx in
        try tx.row("SELECT count(*) AS \"n\" FROM \"big\"")?["n"]
      }
      #expect(after == 4)
    }
  }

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
        Issue.record(
          "db.writeWithoutForeignKeys of a table whose foreign key refers to a column that is not UNIQUE threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed of the foreign key check"
        )
        return
      }
      #expect(failure.step == .foreignKeyCheck)
      #expect(failure.sql == "")
      #expect(failure.message.contains("foreign key mismatch"))
    }
  }

  @Test func aTransactionValueUsedAfterItsBodyIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      // by its address: the compiler refuses a plain captured variable, the gate a nonisolated(unsafe) one
      let address = try await db.write { tx in
        unsafe UInt(bitPattern: Unmanaged.passRetained(tx).toOpaque())
      }
      let kept = try unsafe Unmanaged<SQLiteWriteTx>.fromOpaque(
        #require(UnsafeRawPointer(bitPattern: address))
      ).takeRetainedValue()
      #expect(throws: SQLiteError.transactionEnded) {
        try kept.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }
}

extension TransactionTests {
  @Test func aRebuildNamesEveryRowItLeftReferringToNothing() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (11, 1)")
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }
      }
      guard case .foreignKeyViolations(let left) = refused else {
        Issue.record(
          "db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }, which leaves rows without their parent, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.foreignKeyViolations"
        )
        return
      }
      #expect(left.map(\.rowID).sorted { ($0 ?? 0) < ($1 ?? 0) } == [10, 11])
      #expect(refused?.description.contains("the list stops at") == false)
    }
  }

  @Test func aRebuildListsTheRowsItLeftByTableThenByRowid() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        // enough tables that SQLite keeps them by hash: it checks them in that order, which is not this one
        for table in ["b", "a", "kin", "zebras", "apes", "moles", "c2", "q"] {
          try tx.execute(
            "CREATE TABLE \(identifier: table) (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER NOT NULL REFERENCES \"parents\"(\"id\")) STRICT"
          )
          for id in [2, 1] {
            try tx.execute(
              "INSERT INTO \(identifier: table) (\"id\", \"parent\") VALUES (\(id), 1)")
          }
        }
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }
      }
      guard case .foreignKeyViolations(let left) = refused else {
        Issue.record(
          "db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }, which leaves rows without their parent, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.foreignKeyViolations"
        )
        return
      }
      let got = left.map { "\($0.table) \($0.rowID ?? -1)" }
      let want = [
        "a 1", "a 2", "apes 1", "apes 2", "b 1", "b 2", "c2 1", "c2 2", "children 10", "kin 1",
        "kin 2", "moles 1", "moles 2", "q 1", "q 2", "zebras 1", "zebras 2",
      ]
      #expect(got == want, "the rows left referring to nothing are listed as \(got), want \(want)")
    }
  }

  @Test func aRebuildThatLeavesMoreRowsThanAreListedSaysTheListStops() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        for id in 11..<160 {
          try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (\(id), 1)")
        }
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }
      }
      guard case .foreignKeyViolations(let left) = refused else {
        Issue.record(
          "db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }, which leaves rows without their parent, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.foreignKeyViolations"
        )
        return
      }
      #expect(left.count == 100)
      #expect(
        refused?.description.contains(
          "; the list stops at 100 rows, and more may refer so; copy every row") == true)
    }
  }

  @Test func aBodyThatSwallowedTheRollbackIsToldInWordsThatNothingWasCommitted() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TRIGGER \"no9\" BEFORE INSERT ON \"t\" WHEN NEW.\"x\" = 9 BEGIN SELECT RAISE(ROLLBACK, 'no 9'); END"
        )
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          do { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (9)") } catch {}
        }
      }
      let words = refused?.description ?? ""
      #expect(words.contains("so nothing was committed"), "it says: \(words)")
      #expect(!words.contains("COMMIT"), "it says: \(words)")
    }
  }
}
