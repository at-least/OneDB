import Foundation
import OneSQLite
import TestSupport
import Testing

extension StatementTests {
  @Test func insertReturnsTheIdOfItsOwnRowNotItsTriggers() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"named\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT NOT NULL UNIQUE) STRICT"
        )
        try tx.execute("CREATE TABLE \"log\" (\"id\" INTEGER PRIMARY KEY, \"x\" TEXT) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"logged\" AFTER INSERT ON \"named\" BEGIN INSERT INTO \"log\" (\"id\", \"x\") VALUES (NEW.\"id\" + 100, NEW.\"name\"); END"
        )
        #expect(try tx.insert("INSERT INTO \"named\" (\"name\") VALUES (\("a"))") == 1)
        #expect(
          try tx.insert("INSERT INTO \"named\" (\"name\") VALUES (\("b")) -- the second") == 2)
        let logged: [Int64] = try tx.values("SELECT \"id\" FROM \"log\" ORDER BY \"id\"")
        #expect(logged == [101, 102])
      }
    }
  }

  @Test func anInsertThatInsertedNoRowOrSeveralIsRefusedByInsert() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"named\" (\"name\" TEXT NOT NULL UNIQUE) STRICT")
        try tx.insert("INSERT INTO \"named\" (\"name\") VALUES ('a')")
        let ignored: SQL = "INSERT OR IGNORE INTO \"named\" (\"name\") VALUES (\("a"))"
        let none = #expect(throws: SQLiteError.nothingInserted(sql: ignored.text)) {
          try tx.insert(ignored)
        }
        #expect(
          none?.description.hasSuffix(
            "read it with tx.value as an Int64?, which gives nil where no row was inserted") == true
        )
        // what the words say to write instead
        let skipped: Int64? = try tx.value(
          "INSERT OR IGNORE INTO \"named\" (\"name\") VALUES (\("a")) RETURNING rowid")
        #expect(skipped == nil, "the conflict skipped the row, so the RETURNING gives none")
        let made: Int64? = try tx.value(
          "INSERT INTO \"named\" (\"name\") VALUES (\("d")) ON CONFLICT DO NOTHING RETURNING rowid")
        #expect(made == 2, "the row inserted, the second of the table")
        let several = #expect(throws: SQLiteError.self) {
          try tx.insert("INSERT INTO \"named\" (\"name\") VALUES ('b'), ('c')")
        }
        guard case .severalRows = several else {
          Issue.record(
            "tx.insert of an INSERT of two rows threw \(several.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.severalRows"
          )
          return
        }
      }
    }
  }

  @Test func insertRefusesAStatementThatIsNoPlainInsertAndRunsNothingOfIt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (10)")
        let update: SQL = "UPDATE \"t\" SET \"x\" = \(11)"
        let refused = #expect(throws: SQLiteError.notAnInsert(sql: update.text)) {
          try tx.insert(update)
        }
        #expect(
          refused?.description.hasSuffix(
            "run it with tx.execute, or with tx.row or tx.rows when it has a RETURNING") == true)
        // its first write is the UPDATE's, though its trigger inserts
        try tx.execute("CREATE TABLE \"log\" (\"x\" INTEGER)")
        try tx.execute(
          "CREATE TRIGGER \"logged\" AFTER UPDATE ON \"t\" BEGIN INSERT INTO \"log\" VALUES (new.\"x\"); END"
        )
        let logged: SQL = "UPDATE \"t\" SET \"x\" = \(13) WHERE \"x\" = \(14)"
        #expect(throws: SQLiteError.notAnInsert(sql: logged.text)) { try tx.insert(logged) }
        let own: SQL = "INSERT INTO \"t\" (\"x\") VALUES (12) RETURNING \"x\""
        #expect(throws: SQLiteError.notAnInsert(sql: own.text)) { try tx.insert(own) }
        let found: [Int64] = try tx.values("SELECT \"x\" FROM \"t\"")
        #expect(found == [10])
        try tx.execute(
          "CREATE TABLE \"coded\" (\"code\" TEXT PRIMARY KEY) STRICT, WITHOUT ROWID")
        let keyed: SQL = "INSERT INTO \"coded\" (\"code\") VALUES ('zh')"
        #expect(throws: SQLiteError.insertWithoutRowid(sql: keyed.text, table: .withoutRowid)) {
          try tx.insert(keyed)
        }
      }
    }
  }

  @Test func valueIsNilForNoRowAndForNULLAndRefusesASecondRowOrColumn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (4), (5)")
        let largest: Int64? = try tx.value("SELECT max(\"x\") FROM \"t\"")
        #expect(largest == 5)
        let absent: Int64? = try tx.value("SELECT \"x\" FROM \"t\" WHERE \"x\" = \(9)")
        #expect(absent == nil)
        let null: String? = try tx.value("SELECT NULL")
        #expect(null == nil)
        #expect(throws: SQLiteError.severalRows(sql: "SELECT \"x\" FROM \"t\"")) {
          let x: Int64? = try tx.value("SELECT \"x\" FROM \"t\"")
          return x
        }
        let two: SQL = "SELECT \"x\", \"x\" + 1 AS \"next\" FROM \"t\" WHERE \"x\" = 9"
        let wide = #expect(throws: SQLiteError.notOneColumn(sql: two.text, columns: ["x", "next"]))
        {
          let x: Int64? = try tx.value(two)
          return x
        }
        #expect(
          wide?.description.hasSuffix(
            "select the one column, or read the rows with tx.row or tx.rows") == true)
        let text = #expect(throws: SQLiteError.self) {
          let x: String? = try tx.value("SELECT max(\"x\") AS \"m\" FROM \"t\"")
          return x
        }
        guard case .mismatch(column: "m", _, wanted: "String?", found: .integer(5)) = text else {
          Issue.record(
            "tx.value of SELECT max(\"x\") AS \"m\", the INTEGER 5, read as a String? threw \(text.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.mismatch of column m, wanted String?, found .integer(5)"
          )
          return
        }
      }
    }
  }

  @Test func valuesReadOneColumnAndANULLOnlyIntoOptionals() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"maybe\" (\"n\" INTEGER) STRICT")
        try tx.execute("INSERT INTO \"maybe\" (\"n\") VALUES (1), (NULL), (3)")
      }
      let all: SQL = "SELECT \"n\" FROM \"maybe\" ORDER BY \"rowid\""
      let optionals: [Int64?] = try await db.read { tx in try tx.values(all) }
      #expect(optionals == [1, nil, 3])
      let present: [Int] = try await db.read { tx in
        try tx.values("SELECT \"n\" FROM \"maybe\" WHERE \"n\" IS NOT NULL ORDER BY \"n\"")
      }
      #expect(present == [1, 3])
      let none: [String] = try await db.read { tx in
        try tx.values("SELECT \"n\" FROM \"maybe\" WHERE \"n\" = 9")
      }
      #expect(none == [])
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in
          let values: [Int64] = try tx.values(all)
          return values
        }
      }
      guard case .mismatch(column: "n", _, wanted: "Int64", found: .null) = refused else {
        Issue.record(
          "tx.values(\(all.text)), which holds a NULL, read as [Int64] threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.mismatch of column n, wanted Int64, found .null"
        )
        return
      }
      await #expect(
        throws: SQLiteError.notOneColumn(
          sql: "SELECT \"n\", \"n\" FROM \"maybe\" WHERE \"n\" = 9", columns: ["n", "n"])
      ) {
        try await db.read { tx in
          let values: [Int64] = try tx.values("SELECT \"n\", \"n\" FROM \"maybe\" WHERE \"n\" = 9")
          return values
        }
      }
    }
  }

  @Test func prepareRefusesWhatACallWouldBeforeRunningAndRunsNothing() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.prepare("INSERT INTO \"t\" (\"x\") VALUES (\(1))")
        try tx.prepare("DELETE FROM \"t\"")
        let missing = #expect(throws: SQLiteError.self) {
          try tx.prepare("SELECT \"missing\" FROM \"t\" WHERE \"x\" = \(1)")
        }
        guard case .failed(let failure) = missing else {
          Issue.record(
            "tx.prepare of a SELECT of \"missing\", a column the schema lacks, threw \(missing.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
          )
          return
        }
        #expect(failure.message.hasPrefix("no such column: \"missing\""))
        let byHand: SQL = "SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1) OR \"x\" = ?"
        #expect(throws: SQLiteError.handParameter(sql: byHand.text)) { try tx.prepare(byHand) }
        let two: SQL = "SELECT 1; SELECT 2"
        #expect(throws: SQLiteError.severalStatements(sql: two.text)) { try tx.prepare(two) }
        #expect(throws: SQLiteError.transactionControl(sql: "COMMIT")) { try tx.prepare("COMMIT") }
      }
      #expect(try await rowCountOfT(in: db) == 0)
      _ = try await db.read { tx in try tx.prepare("INSERT INTO \"t\" (\"x\") VALUES (\(1))") }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }

  @Test func prepareGivesTheColumnsAStatementReturns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        let reading = try tx.prepare("SELECT \"x\", 1 AS \"one\" FROM \"t\"")
        #expect(reading == ["x", "one"])
        let returning = try tx.prepare("INSERT INTO \"t\" (\"x\") VALUES (\(1)) RETURNING \"x\"")
        #expect(returning == ["x"])
        let writing = try tx.prepare("INSERT INTO \"t\" (\"x\") VALUES (\(1))")
        #expect(writing == [])
      }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }

  @Test func theTypeOfAColumnMayStandOnTheClosureThatConvertsIt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      @Sendable func length(_ text: String?) -> Int { text?.count ?? -1 }
      try await db.read { tx in
        let lengths = try tx.values("SELECT 'ab' UNION ALL SELECT 'abc'").map { (text: String) in
          length(text)
        }
        #expect(lengths == [2, 3])
        #expect(try tx.value("SELECT 'ab'").map { (text: String) in length(text) } == 2)
        // the closure states no type, and what it calls takes an Optional: NULL is read as nil
        let unstated = try tx.values("SELECT NULL").map { length($0) }
        #expect(unstated == [-1])
        #expect(throws: SQLiteError.self) {
          try tx.values("SELECT NULL").map { (text: String) in length(text) }
        }
      }
    }
  }

  @Test func prepareChecksAgainstTheSchemaAsItStandsNow() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let reading: SQL = "SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1)"
      try await db.write { tx in
        try tx.prepare(reading)
        try tx.execute("ALTER TABLE \"t\" RENAME COLUMN \"x\" TO \"y\"")
        let refused = #expect(throws: SQLiteError.self) { try tx.prepare(reading) }
        guard case .failed(let failure) = refused else {
          Issue.record(
            "tx.prepare(\(reading.text)), prepared once before and its column x since renamed y, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
          )
          return
        }
        #expect(failure.message.hasPrefix("no such column: \"x\""))
      }
    }
  }

  @Test(arguments: ["ORDER BY", "order by", "GROUP BY", "ORDER\n  BY", "WHERE 1 = 1 ORDER BY"])
  func aValueWhereOrderByOrGroupByTakesAColumnIsRefusedWithItsFix(_ clause: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let column = "x"
      let sql: SQL = "SELECT \"x\" FROM \"t\" \(sql: SQL(trusted: clause)) \(column)"
      let refused = await #expect(
        throws: SQLiteError.valueOrdersNothing(sql: sql.text, valueNumber: 1)
      ) {
        try await db.read { tx in try tx.rows(sql) }
      }
      #expect(
        refused?.description.hasSuffix(
          "write a column's name as \\(identifier:), and a direction or an expression in the SQL itself"
        ) == true)
      await #expect(throws: SQLiteError.valueOrdersNothing(sql: sql.text, valueNumber: 1)) {
        try await db.read { tx in try tx.prepare(sql) }
      }
    }
  }

  @Test func aValueElsewhereInAnOrderedStatementIsBound() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3), (1), (2)")
        let found: [Int64] = try tx.values(
          "SELECT \"x\" FROM \"t\" WHERE \"x\" > \(1) ORDER BY \(identifier: "x") DESC LIMIT \(5)")
        #expect(found == [3, 2])
        let pinnedFirst: [Int64] = try tx.values(
          "SELECT \"x\" FROM \"t\" ORDER BY \(2) = \"x\" DESC, \"x\"")
        #expect(pinnedFirst == [2, 1, 3])
        let quoted: SQL = "SELECT 'a ORDER BY \("x")' AS \"x\""
        #expect(throws: SQLiteError.valueNotAParameter(sql: quoted.text, valueNumber: 1)) {
          try tx.rows(quoted)
        }
        let window: SQL =
          "SELECT row_number() OVER (PARTITION BY \("x")) AS \"n\" FROM \"t\""
        #expect(throws: SQLiteError.valueOrdersNothing(sql: window.text, valueNumber: 1)) {
          try tx.rows(window)
        }
      }
    }
  }

  @Test(arguments: [
    "REPLACE INTO \"keyed\" (\"k\") VALUES (7)", "insert into \"keyed\" (\"k\") VALUES (7)",
    "\n  INSERT INTO \"keyed\" (\"k\") VALUES (7)", "Replace Into \"keyed\" (\"k\") VALUES (7)",
  ])
  func insertTakesAStatementThatOpensWithInsertOrReplaceInAnyCaseAfterBlanks(_ statement: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let id = try await db.write { tx in
        try tx.execute("CREATE TABLE \"keyed\" (\"k\" INTEGER PRIMARY KEY) STRICT")
        return try tx.insert(SQL(trusted: statement))
      }
      #expect(id == 7, "the id tx.insert returned for `\(statement)`")
    }
  }

  @Test func aReadMayNotWriteThroughValueOrValuesEither() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1) RETURNING \"x\""
      await #expect(throws: SQLiteError.writeInRead(sql: sql.text)) {
        try await db.read { tx in
          let x: Int64? = try tx.value(sql)
          return x
        }
      }
      await #expect(throws: SQLiteError.writeInRead(sql: sql.text)) {
        try await db.read { tx in
          let xs: [Int64] = try tx.values(sql)
          return xs
        }
      }
      #expect(try await rowCountOfT(in: db) == 0)
    }
  }

  @Test(arguments: [
    ", \"x\"", ";", " ASC", " DESC", " desc", " COLLATE NOCASE", " NULLS LAST", " LIMIT 1",
  ])
  func aValueThatIsTheWholeFirstTermOfAnOrderingIsRefusedWhateverFollowsIt(_ following: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let column = "x"
      let sql: SQL = "SELECT \"x\" FROM \"t\" ORDER BY \(column)\(sql: SQL(trusted: following))"
      await #expect(throws: SQLiteError.valueOrdersNothing(sql: sql.text, valueNumber: 1)) {
        try await db.read { tx in try tx.rows(sql) }
      }
    }
  }

  @Test(arguments: [
    "SELECT count(*) AS \"n\" FROM \"t\" GROUP BY \u{0} ORDER BY \"n\"",
    "SELECT count(*) AS \"n\" FROM \"t\" GROUP BY \u{0} HAVING count(*) > 1",
    "SELECT rank() OVER (PARTITION BY \u{0} ORDER BY \"x\") AS \"r\" FROM \"t\"",
    "SELECT \"x\" FROM \"t\" GROUP BY \u{0} UNION SELECT 1 AS \"x\"",
  ])
  func aValueThatIsTheWholeTermOfAGroupingBeforeTheNextClauseIsRefused(_ statement: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let parts = statement.split(separator: "\u{0}", omittingEmptySubsequences: false).map(
        String.init)
      let column = "x"
      let sql: SQL = "\(sql: SQL(trusted: parts[0]))\(column)\(sql: SQL(trusted: parts[1]))"
      await #expect(throws: SQLiteError.valueOrdersNothing(sql: sql.text, valueNumber: 1)) {
        try await db.read { tx in try tx.rows(sql) }
      }
    }
  }

  @Test func aValueInACommentAfterOrderByIsToldItIsNoParameter() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let column = "x"
      let sql: SQL = "SELECT \"x\" FROM \"t\" -- ORDER BY \(column)"
      await #expect(throws: SQLiteError.valueNotAParameter(sql: sql.text, valueNumber: 1)) {
        try await db.read { tx in try tx.rows(sql) }
      }
    }
  }

  @Test func theWordsOfARefusalSayWhichValueAndWhatToChange() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let nan = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in try tx.rows("SELECT \(1) AS \"a\", \(Double.nan) AS \"b\"") }
      }
      #expect(nan?.description.hasPrefix("interpolated value 2 (shown as :value2) of ") == true)
      let nul = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in try tx.rows(SQL(trusted: "SELECT 1 AS \"a\0\"")) }
      }
      #expect(
        nul?.description.hasSuffix(
          "the NUL came in the literal, in SQL(trusted:) or in \\(identifier:): a text that may hold one is interpolated as \\(value)"
        ) == true, "a NUL in the SQL says: \(nul.map { "\($0)" } ?? "no SQLiteError")")
      let setting = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("PRAGMA defer_foreign_keys = ON") }
      }
      let words = setting?.description ?? ""
      #expect(
        words.hasPrefix(
          "this statement would change a setting the package fixes, or keep data outside the file: `PRAGMA defer_foreign_keys = ON`; a body sets only PRAGMA user_version, "
        ), "a refused setting says: \(words)")
    }
  }
}

extension TransactionTests {
  @Test func vacuumSaysWhetherTheFileHasItsNewSizeAlready() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let reading = Latch()
      let read = Task {
        try await db.read { tx in
          _ = try tx.rows("SELECT \"x\" FROM \"t\"")
          try reading.hold()
        }
      }
      try await reading.waitEntered()
      let whileRead = try await db.vacuum()
      reading.release()
      try await read.value
      #expect(
        !whileRead,
        "db.vacuum() returned true while a read held the log, want false: the file gets its new size at a later write"
      )
      #expect(try await db.vacuum())
    }
  }

  @Test(arguments: [
    "DELETE FROM \"t\" WHERE \"x\" = 1", "INSERT INTO \"t\" (\"x\") VALUES (2)",
    "UPDATE \"t\" SET \"x\" = 3", "CREATE TABLE \"u\" (\"x\" INTEGER) STRICT",
  ])
  func aReadExplainsAStatementThatWritesAndRunsNothingOfIt(_ writing: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let steps = try await db.read { tx in
        _ = try tx.rows("EXPLAIN QUERY PLAN \(sql: SQL(trusted: writing))")
        return try tx.rows("EXPLAIN \(sql: SQL(trusted: writing))").count
      }
      #expect(steps > 0, "EXPLAIN of \(writing) gave no step")
      let after: [Int64] = try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
      #expect(after == [1])
      let tables: Int64? = try await db.read { tx in
        try tx.value("SELECT count(*) FROM sqlite_schema")
      }
      #expect(tables == 1)
    }
  }

  @Test func rowsOfAReturningThatMatchesNoRowAreNone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let deleted: [Int64] = try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        #expect(try tx.rows("DELETE FROM \"t\" WHERE \"x\" = 9 RETURNING \"x\"").count == 0)
        return try tx.values("DELETE FROM \"t\" WHERE \"x\" = 9 RETURNING \"x\"")
      }
      #expect(deleted == [])
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }
}

extension StatementTests {
  @Test(arguments: [
    "INSERT INTO \"keyed\" (\"k\") VALUES (7);", "INSERT INTO \"keyed\" (\"k\") VALUES (7);\n",
  ])
  func insertTakesAStatementEndingInASemicolonAsExecuteDoes(_ statement: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let id = try await db.write { tx in
        try tx.execute("CREATE TABLE \"keyed\" (\"k\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1);")
        return try tx.insert(SQL(trusted: statement))
      }
      #expect(id == 7, "the id tx.insert returned for `\(statement)`")
    }
  }

  @Test(arguments: [
    "-- the first key\nINSERT INTO \"keyed\" (\"k\") VALUES (7)",
    "/* the first key */ INSERT INTO \"keyed\" (\"k\") VALUES (7)",
  ])
  func insertTakesAnInsertThatOpensWithACommentAsSQLiteDoes(_ statement: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let id = try await db.write { tx in
        try tx.execute("CREATE TABLE \"keyed\" (\"k\" INTEGER PRIMARY KEY) STRICT")
        return try tx.insert(SQL(trusted: statement))
      }
      #expect(id == 7, "the id tx.insert returned for `\(statement)`")
    }
  }

  @Test func insertTakesAnInsertThatAWithOpens() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let id = try await db.write { tx in
        try tx.execute("CREATE TABLE \"keyed\" (\"k\" INTEGER PRIMARY KEY) STRICT")
        return try tx.insert(
          "WITH \"seven\" (\"k\") AS (SELECT \(7)) INSERT INTO \"keyed\" (\"k\") SELECT \"k\" FROM \"seven\""
        )
      }
      #expect(id == 7)
    }
  }

  @Test func insertRefusesWhatWritesTheSchemaFirst() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        for made: SQL in [
          "CREATE TABLE \"z\" (\"a\")", "CREATE TABLE \"y\" AS SELECT \"x\" FROM \"t\"",
          "CREATE INDEX \"t_x\" ON \"t\" (\"x\")",
        ] {
          #expect(throws: SQLiteError.notAnInsert(sql: made.text)) { try tx.insert(made) }
        }
      }
    }
  }

  @Test func insertRefusesATableWhoseRowidSQLiteDoesNotGiveBack() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE VIRTUAL TABLE \"found\" USING fts5(\"words\")")
        let searched: SQL = "INSERT INTO \"found\" (\"words\") VALUES (\("a b"))"
        #expect(throws: SQLiteError.insertWithoutRowid(sql: searched.text, table: .virtual)) {
          try tx.insert(searched)
        }
        try tx.execute("CREATE VIEW \"shown\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute(
          "CREATE TRIGGER \"shows\" INSTEAD OF INSERT ON \"shown\" BEGIN INSERT INTO \"t\" VALUES (new.\"x\"); END"
        )
        let viewed: SQL = "INSERT INTO \"shown\" (\"x\") VALUES (\(1))"
        #expect(throws: SQLiteError.insertWithoutRowid(sql: viewed.text, table: .view)) {
          try tx.insert(viewed)
        }
        let rows: Int64? = try tx.value("SELECT count(*) FROM \"t\"")
        #expect(rows == 0)
      }
    }
  }

  @Test func insertTellsAnUnfinishedInsertFromOneThatIsNoInsert() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let unfinished: SQL = "INSERT INTO \"t\" (\"x\") SELECT \(1) WHERE"
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.insert(unfinished) }
      }
      guard case .failed(let failure) = refused else {
        Issue.record(
          "tx.insert(\(unfinished.text)), an unfinished INSERT, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed with SQLite's syntax error"
        )
        return
      }
      #expect(failure.sql == unfinished.text)
    }
  }

  @Test func insertTellsAMissingRowidOfItsSelectFromATableWithoutRowid() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute(
            "CREATE TABLE \"coded\" (\"code\" TEXT PRIMARY KEY) STRICT, WITHOUT ROWID")
          return try tx.insert("INSERT INTO \"t\" (\"x\") SELECT rowid FROM \"coded\"")
        }
      }
      guard case .failed(let failure) = refused else {
        Issue.record(
          "tx.insert of an INSERT into t that SELECTs rowid from coded, a WITHOUT ROWID table, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed with SQLite's no such column"
        )
        return
      }
      #expect(failure.message == "no such column: rowid")
    }
  }

  @Test func anErrorOfInsertNamesTheStatementTheCallerWrote() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let null: Int64? = nil
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (\(null))"
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.insert(sql) }
      }
      guard case .constraint(let failure) = refused else {
        Issue.record(
          "tx.insert(\(sql.text)) of a NULL into a NOT NULL column threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(
        failure.sql == sql.text,
        "the error names `\(failure.sql)`, want the caller's own `\(sql.text)`")
      let two: SQL = "INSERT INTO \"t\" (\"x\") VALUES (\(1)), (\(2))"
      await #expect(throws: SQLiteError.severalRows(sql: two.text)) {
        try await db.write { tx in try tx.insert(two) }
      }
    }
  }

  @Test(arguments: [" -- the newest first", " /* the newest first */", "\n-- by name"])
  func aValueThatOrdersNothingIsRefusedWhenACommentFollowsIt(_ following: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let column = "x"
      let sql: SQL = "SELECT \"x\" FROM \"t\" ORDER BY \(column)\(sql: SQL(trusted: following))"
      await #expect(throws: SQLiteError.valueOrdersNothing(sql: sql.text, valueNumber: 1)) {
        try await db.read { tx in try tx.rows(sql) }
      }
    }
  }

  @Test func insertRefusesATableMadeVirtualSinceItsTextWasFirstGiven() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"found\" (\"words\") VALUES (\("a b"))"
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"found\" (\"words\" TEXT) STRICT")
        #expect(try tx.insert(sql) == 1)
      }
      await #expect(throws: SQLiteError.insertWithoutRowid(sql: sql.text, table: .virtual)) {
        try await db.write { tx in
          try tx.execute("DROP TABLE \"found\"")
          try tx.execute("CREATE VIRTUAL TABLE \"found\" USING fts5(\"words\")")
          return try tx.insert(sql)
        }
      }
      let keyed: SQL = "INSERT INTO \"coded\" (\"code\") VALUES (\("zh"))"
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"coded\" (\"code\" TEXT) STRICT")
        #expect(try tx.insert(keyed) == 1)
      }
      await #expect(throws: SQLiteError.insertWithoutRowid(sql: keyed.text, table: .withoutRowid)) {
        try await db.write { tx in
          try tx.execute("DROP TABLE \"coded\"")
          try tx.execute("CREATE TABLE \"coded\" (\"code\" TEXT PRIMARY KEY) STRICT, WITHOUT ROWID")
          return try tx.insert(keyed)
        }
      }
    }
  }

  @Test func insertRefusesAValuesNameWrittenByHandAfterTheSameTextWithTheValue() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.insert("INSERT INTO \"t\" (\"x\") VALUES (\(1))")
        let hand: SQL = "INSERT INTO \"t\" (\"x\") VALUES (:value1)"
        #expect(throws: SQLiteError.handParameter(sql: hand.text)) { try tx.insert(hand) }
      }
    }
  }

  @Test func insertReturnsTheRowsIdWhereAColumnIsNamedRowid() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"mirrored\" (\"rowid\" INTEGER, \"name\" TEXT) STRICT")
        try tx.execute("INSERT INTO \"mirrored\" VALUES (7, 'a')")
        let id = try tx.insert(
          "INSERT INTO \"mirrored\" (\"rowid\", \"name\") VALUES (\(42), 'b')")
        let made: Int64? = try tx.value("SELECT _rowid_ FROM \"mirrored\" WHERE \"name\" = 'b'")
        #expect(id == made, "insert returned the column named rowid, \(id), not the row's id")
        try tx.execute(
          "CREATE TABLE \"hidden\" (\"rowid\" INTEGER, \"_rowid_\" INTEGER, \"OID\" INTEGER) STRICT"
        )
        let hidden: SQL = "INSERT INTO \"hidden\" VALUES (1, 2, 3)"
        #expect(throws: SQLiteError.insertWithoutRowid(sql: hidden.text, table: .rowidNamesTaken)) {
          try tx.insert(hidden)
        }
      }
    }
  }

  @Test func theWordsOfInsertWithoutRowidNameOnlyAFixThatGivesTheIdOfTheRowMade() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"coded\" (\"code\" TEXT PRIMARY KEY) STRICT, WITHOUT ROWID")
        try tx.execute("CREATE VIEW \"shown\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute(
          "CREATE TRIGGER \"shows\" INSTEAD OF INSERT ON \"shown\" BEGIN INSERT INTO \"t\" VALUES (new.\"x\"); END"
        )
        try tx.execute("CREATE VIRTUAL TABLE \"found\" USING fts5(\"words\")")
        try tx.insert("INSERT INTO \"t\" (\"x\") VALUES (1)")
        let earlier: Int64? = try tx.value("SELECT last_insert_rowid()")

        // a WITHOUT ROWID table and a view: SELECT last_insert_rowid() still gives the earlier insert's id
        let kinds: [(SQL, SQLiteInsertTarget)] = [
          ("INSERT INTO \"coded\" (\"code\") VALUES (\("a"))", .withoutRowid),
          ("INSERT INTO \"shown\" (\"x\") VALUES (\(9))", .view),
        ]
        for (sql, kind) in kinds {
          let refused = #expect(throws: SQLiteError.insertWithoutRowid(sql: sql.text, table: kind))
          {
            try tx.insert(sql)
          }
          try tx.execute(sql)
          let after: Int64? = try tx.value("SELECT last_insert_rowid()")
          #expect(
            after == earlier,
            "SELECT last_insert_rowid() after tx.execute(\(sql.text)) gives another id than before it, want the earlier insert's: where it gives the row's own, the words of the refusal may name it as the fix"
          )
          #expect(
            refused?.description.contains("last_insert_rowid") == false,
            "the words for \(sql.text) name SELECT last_insert_rowid(), which gives \(after.map { "\($0)" } ?? "NULL"), an earlier insert's id"
          )
        }

        // an FTS5 table: a RETURNING of its key, the rowid, gives -1
        let searched: SQL = "INSERT INTO \"found\" (\"words\") VALUES (\("a b"))"
        let refused = #expect(
          throws: SQLiteError.insertWithoutRowid(sql: searched.text, table: .virtual)
        ) {
          try tx.insert(searched)
        }
        let returned = try tx.row(
          "INSERT INTO \"found\" (\"words\") VALUES (\("c d")) RETURNING rowid AS \"id\"")
        let id: Int64? = try returned?["id"]
        let made: Int64? = try tx.value("SELECT max(rowid) FROM \"found\"")
        #expect(id == -1, "a RETURNING of an FTS5 table's rowid SQLite chose gives -1")
        #expect(made == 1)
        // the words' fix gives the id
        try tx.execute(searched)
        let afterExecute: Int64? = try tx.value("SELECT last_insert_rowid()")
        let latest: Int64? = try tx.value("SELECT max(rowid) FROM \"found\"")
        #expect(afterExecute == latest)
        #expect(latest == 2)
        #expect(
          refused?.description.contains("RETURNING") == false,
          "the words for an FTS5 table name a RETURNING of its key, which gives -1")
      }
    }
  }
}
