import Foundation
import OneDB
import TestSupport
import Testing

extension ValueTests {
  @Test func aDateIsStoredAsTextToTheMillisecondAndReadsBackAsThatInstant() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"times\" (\"at\" TEXT NOT NULL) STRICT")
      }
      let cases: [(seconds: Double, text: String)] = [
        (0, "2001-01-01 00:00:00.000"),
        (-12_622_780_800, "1601-01-01 00:00:00.000"),
        (86_400 * 31 + 3_723.25, "2001-02-01 01:02:03.250"),
        (0.000_4, "2001-01-01 00:00:00.000"),
        (0.000_6, "2001-01-01 00:00:00.001"),
      ]
      for (seconds, text) in cases {
        let date = Date(timeIntervalSinceReferenceDate: seconds)
        let row = try #require(
          try await db.write { tx in
            try tx.execute("DELETE FROM \"times\"")
            return try tx.row("INSERT INTO \"times\" (\"at\") VALUES (\(date)) RETURNING \"at\"")
          })
        #expect(try row["at"] as String == text)
        let back: Date = try row["at"]
        #expect(
          abs(back.timeIntervalSinceReferenceDate - seconds) < 0.000_6,
          "\(text) read back as \(back)")
      }
    }
  }

  @Test func everyGoldenInstantIsStoredAndReadBackAsGRDBDoes() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let goldens = try goldenDates()
      #expect(goldens.count == 9009)
      let (wrong, firstWrong) = try await db.read { tx in
        var written = 0
        var read = 0
        var firstWrong = "none"
        for golden in goldens {
          let stored: String? = try tx.row("SELECT \(golden.date) AS \"at\"")?["at"]
          if stored != golden.text {
            if written + read == 0 {
              firstWrong =
                "the Date \(golden.date.timeIntervalSinceReferenceDate) s since 2001 is stored as \(stored ?? "NULL"), want \(golden.text)"
            }
            written += 1
          }
          let back: Date? = try tx.row("SELECT \(golden.text) AS \"at\"")?["at"]
          if back?.timeIntervalSinceReferenceDate.bitPattern != golden.readBack {
            if written + read == 0 {
              let seconds = back.map { "\($0.timeIntervalSinceReferenceDate)" } ?? "NULL"
              firstWrong =
                "\(golden.text) is read back as \(seconds) s since 2001, want \(Double(bitPattern: golden.readBack))"
            }
            read += 1
          }
        }
        return ([written, read], firstWrong)
      }
      #expect(
        wrong == [0, 0],
        "[instants stored, texts read back] otherwise than GRDB does: \(wrong), want none; the first: \(firstWrong)"
      )
    }
  }

  /// The bits are each text's quotient, computed outside Swift: GRDB 7.12.1 reads these four one double lower.
  @Test func aStoredTimeNear2001ReadsBackAsTheDoubleNearestItsMillisecond() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let cases: [(text: String, bits: UInt64)] = [
        ("2001-01-02 11:56:43.892", 0x40ff_97be_45a1_cac1),
        ("2001-01-09 20:33:57.805", 0x4127_5a6b_9c28_f5c3),
        ("2000-12-31 08:29:14.861", 0xc0eb_44a4_72b0_20c5),
        ("2000-12-21 12:37:46.614", 0xc12b_9dca_c5a1_cac1),
      ]
      for (text, bits) in cases {
        let back: Date = try #require(
          try await db.read { tx in try tx.row("SELECT \(text) AS \"at\"")?["at"] })
        #expect(back.timeIntervalSinceReferenceDate.bitPattern == bits, "\(text) read back")
        let again: String? = try await db.read { tx in try tx.row("SELECT \(back) AS \"at\"")?["at"]
        }
        #expect(again == text)
      }
    }
  }

  @Test func aTextThatIsNoStoredTimeDoesNotReadAsADate() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      for text in ["2001-02-30 00:00:00.000", "2001-01-01T00:00:00.000", "2001-01-01 00:00:00"] {
        let row = try #require(try await db.read { tx in try tx.row("SELECT \(text) AS \"at\"") })
        let refused = #expect(throws: SQLiteError.self, "\(text) read as a Date") {
          _ = try row["at"] as Date
        }
        if case .mismatch = refused {
        } else {
          Issue.record(
            "row[\"at\"] of the text \(text), read as a Date, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.mismatch"
          )
        }
      }
    }
  }
}

extension TransactionTests {
  @Test func aRebuildThatLeavesARowReferringToNothingNamesTheRowAndCommitsNothing() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }
      }
      guard case .foreignKeyViolations(let left) = refused else {
        Issue.record(
          "db.writeWithoutForeignKeys { tx in try rebuildParents(tx, copying: false) }, which leaves a child without its parent, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.foreignKeyViolations"
        )
        return
      }
      #expect(left.map(\.table) == ["children"])
      #expect(left.map(\.rowID) == [10])
      #expect(left.map(\.parent) == ["parents"])
      #expect(try await childIDs(in: db) == [10])
      let columns = try await db.read { tx in
        try tx.rows("SELECT \"name\" FROM pragma_table_info('parents')").map {
          try $0["name"] as String
        }
      }
      #expect(
        columns == ["id"],
        "parents has the columns \(columns) after the refused rebuild, want [\"id\"]: the rebuild rolled back whole"
      )
    }
  }
}

extension StatementTests {
  @Test(arguments: [
    "PRAGMA query_only = ON", "PRAGMA foreign_keys = OFF", "PRAGMA journal_mode = DELETE",
    "PRAGMA locking_mode = EXCLUSIVE", "PRAGMA busy_timeout = 0", "PRAGMA wal_checkpoint(TRUNCATE)",
    "PRAGMA temp.user_version = 4", "PRAGMA defer_foreign_keys = ON",
    "ATTACH DATABASE 'other.db' AS \"other\"",
    "CREATE TEMP TABLE \"mine\" (\"x\" INTEGER)", "CREATE TABLE temp.\"mine\" (\"x\" INTEGER)",
    "CREATE TEMP VIEW \"mine\" AS SELECT 1 AS \"x\"",
    "CREATE TEMP TRIGGER \"mine\" AFTER INSERT ON \"t\" BEGIN DELETE FROM \"t\"; END",
    "DETACH DATABASE \"main\"",
  ])
  func aStatementThatWouldChangeTheConnectionIsRefusedAndChangesNothing(_ setting: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.connectionSetting(sql: setting)) {
        try await db.write { tx in try tx.execute(SQL(trusted: setting)) }
      }
      let behind = "SELECT 1 AS \"x\"; " + setting
      await #expect(throws: SQLiteError.severalStatements(sql: behind)) {
        _ = try await db.write { tx in try tx.rows(SQL(trusted: behind)) }
      }
      let after = try await db.write { tx in
        let keys: Int64? = try tx.row("PRAGMA foreign_keys")?["foreign_keys"]
        let locking: String? = try tx.row("PRAGMA locking_mode")?["locking_mode"]
        let timeout: Int64? = try tx.row("PRAGMA busy_timeout")?["timeout"]
        let journal: String? = try tx.row("PRAGMA journal_mode")?["journal_mode"]
        let readOnly: Int64? = try tx.row("PRAGMA query_only")?["query_only"]
        let attached = try tx.rows("PRAGMA database_list").map { try $0["name"] as String }
        let temporary = try tx.rows("SELECT \"name\" FROM sqlite_temp_schema").count
        let version: Int64? = try tx.row("PRAGMA temp.user_version")?["user_version"]
        let deferred: Int64? = try tx.value("PRAGMA defer_foreign_keys")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        return
          "\(keys ?? -1) \(locking ?? "") \(timeout ?? -1) \(journal ?? "") \(readOnly ?? -1) \(attached) \(temporary) \(version ?? -1) \(deferred ?? -1)"
      }
      // reading sqlite_temp_schema is what lists "temp"
      #expect(
        after == "1 normal 10000 wal 0 [\"main\", \"temp\"] 0 0 0",
        "after the refused \(setting) the writer's connection has \(after): in order foreign_keys, locking_mode, busy_timeout, journal_mode, query_only, the attached databases, the count of temporary objects, temp.user_version and defer_foreign_keys, where -1 or an empty text is a PRAGMA that gave no value"
      )
    }
  }
}

extension StatementTests {
  /// SQLite sets this PRAGMA while it parses, whatever becomes of the statement after.
  @Test func nothingOfARefusedCallsSecondStatementActsNotEvenWhatActsAtItsParse() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let deferred: Int64? = try await db.write { tx in
        let behind: SQL = "SELECT 1 AS \"x\"; PRAGMA defer_foreign_keys = ON"
        #expect(throws: SQLiteError.severalStatements(sql: behind.text)) { _ = try tx.rows(behind) }
        return try tx.value("PRAGMA defer_foreign_keys")
      }
      #expect(deferred == 0)
    }
  }
}

extension SQLTests {
  @Test func aParameterByHandIsRefusedAmongMoreValuesThanHalfOfSQLitesLimit() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      var list: SQL = "\(0)"
      for _ in 0..<14 { list = "\(sql: list), \(sql: list)" }
      let whole: SQL = "SELECT 1 AS \"x\" WHERE \(0) IN (\(sql: list))"
      let byHand: SQL = "SELECT 1 AS \"x\" WHERE \(0) IN (\(sql: list), ?1)"
      #expect(try await db.read { tx in try tx.rows(whole).count } == 1)
      await #expect(throws: SQLiteError.handParameter(sql: byHand.text)) {
        _ = try await db.read { tx in try tx.rows(byHand) }
      }
    }
  }
}

extension FileTests {
  @Test func aFileThisProcessMayNotWriteIsRefusedWhenOpened() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "kept.db").path
      let made = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await made.write { tx in try tx.execute("CREATE TABLE \"a\" (\"b\" INTEGER) STRICT") }
      await made.close()
      for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o444], ofItemAtPath: folder.appending(path: name).path)
      }
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .madeIfMissing) of a file this process may only read threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(
        failure.message == "this process may read the file but not write it: make the file writable"
      )
      #expect(try openPaths().filter { $0.hasPrefix(path) } == [])
    }
  }

  @Test func aFileThatIsNoDatabaseIsRefusedWithItsPathAndSQLitesCode() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "notes.db").path
      #expect(
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x21, count: 300)))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .madeIfMissing) of a file that holds 300 exclamation marks threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.code == 26, "SQLITE_NOTADB")
      #expect(failure.isNotADatabase)
      #expect(!failure.isCorrupt)
    }
  }

  @Test func aStatementThatMeetsADamagedPageSaysTheFileIsCorrupt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let pageSize: Int? = try await db.read { tx in try tx.value("PRAGMA page_size") }
      await db.close()
      let path = folder.appending(path: "test.db")
      var bytes = try Data(contentsOf: path)
      let secondPage = try #require(pageSize)
      bytes.replaceSubrange(secondPage..<secondPage + 8, with: Data(repeating: 0xEE, count: 8))
      try bytes.write(to: path)
      let damaged = try SQLiteDatabase(path: path.path, file: .madeIfMissing)
      let refused = await #expect(throws: SQLiteError.self) {
        _ = try await rowCountOfT(in: damaged)
      }
      guard case .failed(let failure) = refused else {
        Issue.record(
          "SELECT count(*) of t, whose page in the file was overwritten with 0xEE, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
        return
      }
      #expect(failure.isCorrupt, "the code is \(failure.code)")
      #expect(!failure.isNotADatabase)
      await damaged.close()
    }
  }
}

extension FileTests {
  @Test func aDatabaseLetGoHoldsNoFileOpen() async throws {
    try await withScratch { folder in
      do {
        let db = try await freshDatabase(folder)
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(1))") }
        for _ in 0..<8 { #expect(try await rowCountOfT(in: db) == 1) }
        #expect(try openPaths().contains { $0.contains(folder.lastPathComponent) })
      }
      try await until(
        { try !openPaths().contains { $0.contains(folder.lastPathComponent) } },
        awaiting:
          "openPaths() to list no file in the folder \(folder.lastPathComponent), whose SQLiteDatabase was let go without close()"
      )
    }
  }
}

extension FileTests {
  @Test func aClosedDatabaseHoldsNoFileOpenLeavesTheDatabaseFileAloneAndClosesAgain() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(1))") }
      #expect(try await rowCountOfT(in: db) == 1)
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: folder.path).contains("test.db-wal"))
      await db.close()
      #expect(try openPaths().filter { $0.contains(folder.lastPathComponent) } == [])
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["test.db"])
      await db.close()
      #expect(
        try await rowCountOfT(
          in: try SQLiteDatabase(path: folder.appending(path: "test.db").path, file: .madeIfMissing)
        )
          == 1)
    }
  }

  @Test func aFailureSaysWhichStepItCameFrom() async throws {
    try await withScratch { folder in
      let noFile = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: ":memory:", file: .madeIfMissing)
      }
      guard case .cannotOpen(_, let check) = noFile else {
        Issue.record(
          "SQLiteDatabase(path: \":memory:\", file: .madeIfMissing) threw \(noFile.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen"
        )
        return
      }
      #expect(check.step == .openCheck)
      let missing = folder.appending(path: "no/such/folder/a.db").path
      let noFolder = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: missing, file: .madeIfMissing)
      }
      guard case .cannotOpen(_, let sqlites) = noFolder else {
        Issue.record(
          "SQLiteDatabase(path: \(missing), file: .madeIfMissing), whose folder is not there, threw \(noFolder.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen"
        )
        return
      }
      #expect(sqlites.step == .open)
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT \"nothing\" FROM \"nowhere\""
      let wrong = await #expect(throws: SQLiteError.self) {
        _ = try await db.read { tx in try tx.rows(sql) }
      }
      guard case .failed(let own) = wrong else {
        Issue.record(
          "tx.rows(\(sql.text)), a table the schema lacks, threw \(wrong.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
        return
      }
      #expect(own.step == .statement)
      #expect(own.sql == sql.text)
      #expect(wrong?.description.contains(", for `\(sql.text)`") == true)
    }
  }

  /// SQLite leaves a deleted row's bytes in its page unless it is built to overwrite them (`secure_delete`).
  @Test func aDeletedRowsTextIsNoLongerInTheFile() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "test.db")
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT NOT NULL) STRICT")
      }
      let secret = "a-text-to-forget-" + String(repeating: "z", count: 40)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\("kept"))")
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(secret))")
      }
      try await db.write { tx in try tx.execute("DELETE FROM \"notes\" WHERE \"body\" = \(secret)")
      }
      await db.close()
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["test.db"])
      let bytes = try Data(contentsOf: file)
      #expect(bytes.range(of: Data("kept".utf8)) != nil)
      #expect(bytes.range(of: Data(secret.utf8)) == nil, "the deleted text is still in the file")
    }
  }

  @Test func aCallAfterCloseIsRefusedAndToldSo() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await db.close()
      await #expect(throws: SQLiteError.closed) {
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(1))") }
      }
      await #expect(throws: SQLiteError.closed) {
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS \"x\"") }
      }
      await #expect(throws: SQLiteError.closed) { try await db.vacuum() }
      await #expect(throws: SQLiteError.closed) {
        try await db.writeWithoutForeignKeys { tx in try tx.execute("DELETE FROM \"t\"") }
      }
      #expect(
        SQLiteError.closed.description
          == "the database was closed before this call: call close() after the last call, or open the file again with SQLiteDatabase(path:file:)"
      )
    }
  }

  @Test func closeWaitsForTheWriteUnderWayAndRefusesTheCallsMadeAfterIt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let events = Events()
      let holder = Task {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(1))")
          try latch.hold()
        }
        events.add("written")
      }
      try await latch.waitEntered()
      let closing = Task {
        await db.close()
        events.add("closed")
      }
      try await untilCloseBegan(refusing: {
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS \"x\"") }
      })
      #expect(events.list == [])
      latch.release()
      try await holder.value
      await closing.value
      #expect(events.list == ["written", "closed"])
      #expect(
        try await rowCountOfT(
          in: try SQLiteDatabase(path: folder.appending(path: "test.db").path, file: .madeIfMissing)
        )
          == 1)
    }
  }
}

extension StatementTests {
  @Test func aStatementLeftAfterItsFirstRowRunsAgainFromItsStartWithItsNewValues() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      @Sendable func over(_ least: Int64) -> SQL {
        "SELECT \"x\" FROM \"t\" WHERE \"x\" >= \(least) ORDER BY \"x\""
      }
      let seen = try await db.write { tx in
        for x in [1, 2, 3] as [Int64] { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
        #expect(throws: SQLiteError.severalRows(sql: over(0).text)) { _ = try tx.row(over(1)) }
        return try [over(1), over(3), over(2)].map { sql in
          try tx.rows(sql).map { try $0["x"] as Int64 }
        }
      }
      #expect(seen == [[1, 2, 3], [3], [2, 3]])
    }
  }
}

extension TransactionTests {
  @Test func readsRunSideBySide() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let one = DispatchSemaphore(value: 0)
      let two = DispatchSemaphore(value: 0)
      async let a = db.read { _ in
        one.signal()
        try waitFor(two, awaiting: "the second db.read, b, to signal from inside its body")
        return true
      }
      async let b = db.read { _ in
        two.signal()
        try waitFor(one, awaiting: "the first db.read, a, to signal from inside its body")
        return true
      }
      #expect(try await [a, b] == [true, true], "whether each read saw the other inside its body")
    }
  }
}

extension StatementTests {
  @Test(arguments: ["PRAGMA query_only = OFF", "PRAGMA foreign_keys = OFF"])
  func aReadsStatementThatWouldChangeItsConnectionIsRefused(_ setting: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: SQLiteError.connectionSetting(sql: setting)) {
        _ = try await db.read { tx in try tx.rows(SQL(trusted: setting)) }
      }
    }
  }
}
