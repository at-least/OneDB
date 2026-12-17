import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite struct SQLTests {
  @Test func anInterpolatedValueIsBoundNeverSpliced() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let hostile = "x'); DELETE FROM \"t\"; --"
      let sql: SQL = "SELECT \(hostile) AS \"said\", \(7) AS \"n\""
      #expect(sql.text == "SELECT :value1 AS \"said\", :value2 AS \"n\"")
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(1))")
        try tx.execute("CREATE TABLE \"said\" (\"words\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"said\" (\"words\") VALUES (\(hostile))")
      }
      let back: String? = try await db.read { tx in
        try tx.row("SELECT \"words\" FROM \"said\" WHERE \"words\" = \(hostile)")?["words"]
      }
      #expect(back == hostile)
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

  @Test func aListIsOneParameterWhateverItsLength() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3), (40000)")
        try tx.execute("CREATE TABLE \"names\" (\"name\" TEXT NOT NULL) STRICT")
        for name in ["a", "it's", "say \"hi\"", "back\\slash", "tab\there", "雪"] {
          try tx.execute("INSERT INTO \"names\" (\"name\") VALUES (\(name))")
        }
      }
      @Sendable func xs(_ sql: SQL) async throws -> [Int64] {
        try await db.read { tx in try tx.rows(sql).map { try $0["x"] } }
      }
      let some: [Int64] = [3, 1, 99]
      let none: [Int64] = []
      let moreThanSQLitesParameters = Array(Int64(2)...40_000)
      #expect(
        try await xs("SELECT \"x\" FROM \"t\" WHERE \"x\" IN (\(some)) ORDER BY \"x\"") == [1, 3])
      #expect(try await xs("SELECT \"x\" FROM \"t\" WHERE \"x\" IN (\(none))") == [])
      #expect(
        try await xs("SELECT \"x\" FROM \"t\" WHERE \"x\" NOT IN (\(none)) ORDER BY \"x\"")
          == [1, 2, 3, 40_000])
      #expect(
        try await xs(
          "SELECT \"x\" FROM \"t\" WHERE \"x\" IN (\(moreThanSQLitesParameters)) ORDER BY \"x\"")
          == [2, 3, 40_000])
      let wanted = ["it's", "say \"hi\"", "back\\slash", "tab\there", "雪", "absent"]
      let found: [String] = try await db.read { tx in
        try tx.rows(
          "SELECT \"name\" FROM \"names\" WHERE \"name\" IN (\(wanted)) ORDER BY \"rowid\""
        )
        .map { try $0["name"] }
      }
      #expect(found == ["it's", "say \"hi\"", "back\\slash", "tab\there", "雪"])
    }
  }

  @Test func aListComparesItsValuesAsTheyAreWithNoConversionToTheColumnsType() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let found = try await db.write { tx in
        try tx.execute("CREATE TABLE \"codes\" (\"code\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"codes\" (\"code\") VALUES ('1')")
        let digits: [Int64] = [1]
        return [
          try tx.rows("SELECT \"code\" FROM \"codes\" WHERE \"code\" IN (1)").count,
          try tx.rows("SELECT \"code\" FROM \"codes\" WHERE \"code\" IN (\(digits))").count,
          try tx.rows("SELECT \"code\" FROM \"codes\" WHERE \"code\" IN (\(["1"]))").count,
        ]
      }
      #expect(found == [1, 0, 1])
    }
  }

  @Test func aValueStoredTakesItsColumnsTypeAndReadsAsThat() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"typed\" (\"i\" INTEGER, \"r\" REAL, \"s\" TEXT) STRICT")
        try tx.execute("INSERT INTO \"typed\" (\"r\", \"s\") VALUES (\(2), \(5))")
        let row = try #require(
          try tx.row(
            "SELECT \"r\", \"s\", typeof(\"r\") AS \"tr\", typeof(\"s\") AS \"ts\" FROM \"typed\""))
        #expect(try row["tr"] == "real")
        #expect(try row["ts"] == "text")
        #expect(try row["r"] == 2.0)
        #expect(try row["s"] == "5")
        #expect(throws: SQLiteError.self) { _ = try row["r"] as Int64 }
        #expect(throws: SQLiteError.self) { _ = try row["s"] as Int64 }
        let refused = #expect(throws: SQLiteError.self) {
          try tx.execute("INSERT INTO \"typed\" (\"i\") VALUES (\(2.5))")
        }
        guard case .constraint(let failure) = refused else {
          Issue.record(
            "the INSERT of 2.5 into an INTEGER column of a STRICT table threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
          )
          return
        }
        #expect(failure.extendedCode == 3091)
      }
    }
  }

  @Test func textThatIsNotUTF8IsRefusedAndItsBytesAreReadAsData() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let bytes = Data([0x61, 0xFF, 0x62])
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"said\" (\"word\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"said\" (\"word\") VALUES (CAST(\(bytes) AS TEXT))")
      }
      let sql: SQL = "SELECT typeof(\"word\") AS \"type\", \"word\" FROM \"said\""
      await #expect(throws: SQLiteError.notUTF8(column: "word", sql: sql.text)) {
        _ = try await db.read { tx in try tx.rows(sql) }
      }
      let read: Data? = try await db.read { tx in
        #expect(try tx.row("SELECT typeof(\"word\") AS \"type\" FROM \"said\"")?["type"] == "text")
        return try tx.row("SELECT CAST(\"word\" AS BLOB) AS \"bytes\" FROM \"said\"")?["bytes"]
      }
      #expect(read == bytes)
    }
  }

  @Test func theSmallestAndLargestIntegersAreKeptWhole() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ends = [Int64.min, Int64.max]
      let found: [[Int64]] = try await db.write { tx in
        for end in ends { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(end))") }
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (0)")
        let listed: [Int64] = try tx.rows(
          "SELECT \"x\" FROM \"t\" WHERE \"x\" IN (\(ends)) ORDER BY \"x\""
        ).map { try $0["x"] }
        let literal: Int64? = try tx.row(
          "SELECT \"x\" FROM \"t\" WHERE \"x\" = \(literal: Int64.min)")?["x"]
        return [listed, [try #require(literal)]]
      }
      #expect(found == [ends, [Int64.min]])
    }
  }

  @Test func aNULInTextAndTheEmptyValuesAreStoredAndFoundAgain() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = ["a\0b", ""]
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"held\" (\"s\" TEXT NOT NULL, \"d\" BLOB NOT NULL) STRICT")
        for text in texts {
          try tx.execute("INSERT INTO \"held\" (\"s\", \"d\") VALUES (\(text), \(Data()))")
        }
        try tx.execute("INSERT INTO \"held\" (\"s\", \"d\") VALUES (\("a"), \(Data([0, 1, 0])))")
        let one: [String] = try tx.rows("SELECT \"s\" FROM \"held\" WHERE \"s\" = \("a\0b")").map {
          try $0["s"]
        }
        #expect(one == ["a\0b"])
        let listed: [String] = try tx.rows(
          "SELECT \"s\" FROM \"held\" WHERE \"s\" IN (\(texts)) ORDER BY rowid"
        ).map { try $0["s"] }
        #expect(listed == texts)
        let data: [Data] = try tx.rows("SELECT \"d\" FROM \"held\" ORDER BY rowid").map {
          try $0["d"]
        }
        #expect(data == [Data(), Data(), Data([0, 1, 0])])
        let lengths: [Int64] = try tx.rows(
          "SELECT length(CAST(\"s\" AS BLOB)) AS \"n\" FROM \"held\" ORDER BY rowid"
        )
        .map { try $0["n"] }
        #expect(lengths == [3, 0, 1])
      }
    }
  }

  @Test func aValuesParameterEndsWhereTheValueDoes() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT \(3) + \(4)\(literal: 0) AS \"n\""
      #expect(sql.text == "SELECT :value1 + :value2 0 AS \"n\"")
      await #expect(throws: SQLiteError.self) { _ = try await db.read { tx in try tx.rows(sql) } }
      let cast: SQL = "SELECT \(3)::integer AS \"n\""
      #expect(cast.text == "SELECT :value1 ::integer AS \"n\"")
      await #expect(throws: SQLiteError.self) { _ = try await db.read { tx in try tx.rows(cast) } }
      let named: Int64? = try await db.read { tx in try tx.row("SELECT \(3)😀")?["😀"] }
      #expect(named == 3)
      let called: SQL = "SELECT \(3)(2) AS \"n\""
      #expect(called.text == "SELECT :value1 (2) AS \"n\"")
      let refused = await #expect(throws: SQLiteError.self) {
        _ = try await db.read { tx in try tx.rows(called) }
      }
      guard case .failed = refused else {
        Issue.record(
          "tx.rows(\(called.text)) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
        return
      }
      let dollar: SQL = "SELECT \(3)$x AS \"n\""
      #expect(dollar.text == "SELECT :value1 $x AS \"n\"")
      await #expect(throws: SQLiteError.self) {
        _ = try await db.read { tx in try tx.rows(dollar) }
      }
      let apart: Int64? = try await db.read { tx in
        try tx.row("SELECT \(3) +\(literal: 5)-\(4)AS \"n\"")?["n"]
      }
      #expect(apart == 4)
    }
  }

  @Test func aNegativeLiteralAfterAMinusBeginsNoComment() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let eight: Int64? = try await db.read { tx in
        try tx.row("SELECT 5 -\(literal: -3) AS \"x\"")?["x"]
      }
      #expect(eight == 8)
    }
  }

  @Test func aNaNIsRefusedNotStoredAsNULL() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let second: SQL = "INSERT INTO \"reals\" (\"r\") VALUES (\(1.5)), (\(Double.nan))"
      await #expect(throws: SQLiteError.notANumber(sql: second.text, valueNumber: 2)) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"reals\" (\"r\" REAL) STRICT")
          try tx.execute("INSERT INTO \"reals\" (\"r\") VALUES (\(0.5))")
          try tx.execute(second)
        }
      }
      let asValue = SQLiteValue.real(.nan)
      let optional: Double? = .nan
      for sql: SQL in [
        "INSERT INTO \"t\" (\"x\") VALUES (\(asValue))",
        "INSERT INTO \"t\" (\"x\") VALUES (\(optional))",
      ] {
        await #expect(throws: SQLiteError.notANumber(sql: sql.text, valueNumber: 1)) {
          try await db.write { tx in try tx.execute(sql) }
        }
      }
    }
  }

  @Test func anIdentifierIsQuotedAndItsQuoteDoubled() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let table = "odd\" name"
      let sql: SQL = "CREATE TABLE \(identifier: table) (\(identifier: "x") INTEGER) STRICT"
      #expect(sql.text == "CREATE TABLE \"odd\"\" name\" (\"x\" INTEGER) STRICT")
      let names: [String] = try await db.write { tx in
        try tx.execute(sql)
        return try tx.rows("SELECT \"name\" FROM \"sqlite_schema\" WHERE \"name\" = \(table)").map {
          try $0["name"]
        }
      }
      #expect(names == [table])
    }
  }

  @Test func aPartMadeElsewhereBringsItsValuesInOrder() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3), (4)")
      }
      let between: SQL = "\"x\" > \(1) AND \"x\" < \(4)"
      let sql: SQL =
        "SELECT \"x\" + \(10) AS \"x\" FROM \"t\" WHERE \(sql: between) AND \"x\" <> \(3)"
      #expect(
        sql.text
          == "SELECT \"x\" + :value1 AS \"x\" FROM \"t\" WHERE \"x\" > :value2 AND \"x\" < :value3 AND \"x\" <> :value4"
      )
      let xs: [Int64] = try await db.read { tx in try tx.rows(sql).map { try $0["x"] } }
      #expect(xs == [12])
    }
  }

  @Test func aDateOutsideItsYearsIsRefusedWhenItsStatementRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let late = Date(timeIntervalSinceReferenceDate: 252_423_993_600)
      let sql: SQL = "INSERT INTO \"t\" (\"x\") VALUES (\(1) + \(late))"
      await #expect(throws: SQLiteError.dateOutOfRange(late, sql: sql.text, valueNumber: 2)) {
        try await db.write { tx in try tx.execute(sql) }
      }
    }
  }
}

extension SQLTests {
  @Test func aValuesParameterEndsBeforeAnUnderscore() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT \(3)_three"
      #expect(sql.text == "SELECT :value1 _three")
      let named: Int64? = try await db.read { tx in try tx.row(sql)?["_three"] }
      #expect(named == 3)
    }
  }

  @Test func aDateBeforeItsYearsIsRefusedWhenItsStatementRuns() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let aMillisecondBefore1601 = Date(timeIntervalSinceReferenceDate: -12_622_780_800.001)
      let sql: SQL = "SELECT \(aMillisecondBefore1601) AS \"at\""
      await #expect(
        throws: SQLiteError.dateOutOfRange(aMillisecondBefore1601, sql: sql.text, valueNumber: 1)
      ) {
        _ = try await db.read { tx in try tx.rows(sql) }
      }
    }
  }

  @Test func aListOfIntAndALiteralIntAreTakenAsTheirInt64Forms() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ids: [Int] = [3, 1, 99]
      let limit: Int = 1
      let found: [Int64] = try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)")
        return try tx.rows(
          "SELECT \"x\" FROM \"t\" WHERE \"x\" IN (\(ids)) ORDER BY \"x\" DESC LIMIT \(literal: limit)"
        ).map { try $0["x"] }
      }
      #expect(found == [3])
    }
  }

  @Test func aListOfIntFindsEachOfItsValues() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ids: [Int] = [3, 1, 99]
      let found: [Int64] = try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)")
        return try tx.values("SELECT \"x\" FROM \"t\" WHERE \"x\" IN (\(ids)) ORDER BY \"x\"")
      }
      #expect(found == [1, 3])
    }
  }

  @Test func aListWrittenOutsideParenthesesIsToldToStandInThem() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ids: [Int64] = [1, 2]
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in try tx.rows("SELECT \"x\" FROM \"t\" WHERE \"x\" IN \(ids)") }
      }
      let words = refused?.description ?? ""
      #expect(
        words.hasSuffix(
          "; if a list stands there, write it inside parentheses, as in IN (\\(ids))"),
        "the refusal of a bare list says: \(words)")
    }
  }

  @Test func aValueWhereAColumnsNameIsWantedIsToldToWriteAnIdentifier() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let column = "x"
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          let x: Int64? = try tx.row("SELECT \(column) FROM \"t\"")?["x"]
          return x
        }
      }
      let words = refused?.description ?? ""
      #expect(
        words.hasSuffix(
          "a value stands where a column's name is wanted, so write the name as \\(identifier:)"),
        "the refusal of a value read as a column says: \(words)")
    }
  }
}
