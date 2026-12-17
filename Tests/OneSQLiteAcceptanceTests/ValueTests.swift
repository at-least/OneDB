import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite struct ValueTests {
  @Test func everyKindBindsAndReadsBack() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let none: Int64? = nil
      let row = try await db.write { tx in
        try #require(
          try tx.row(
            """
            SELECT \(Int64.max) AS "i64", \(-7) AS "int", \(0.5) AS "real", \(true) AS "yes", \("雪 ok") AS "text",
              \("") AS "empty", \("a\u{0}b") AS "nul", \(Data([0, 1, 255])) AS "blob", \(Data()) AS "noBytes",
              \(SQLiteValue.null) AS "none", \(SQLiteValue.real(2)) AS "value", \(none) AS "optional"
            """))
      }
      #expect(try row["i64"] == Int64.max)
      #expect(try row["int"] == -7)
      #expect(try row["real"] == 0.5)
      #expect(try row["yes"] == true)
      #expect(try row["text"] == "雪 ok")
      #expect(try row["empty"] == "")
      #expect(try row["nul"] == "a\u{0}b")
      #expect(try row["blob"] == Data([0, 1, 255]))
      #expect(try row["noBytes"] == Data())
      #expect(
        try row["noBytes"] as SQLiteValue == .blob(Data()), "an empty blob is a blob, not NULL")
      #expect(try row["empty"] as SQLiteValue == .text(""), "an empty string is text, not NULL")
      #expect(try row["none"] as Int64? == nil)
      #expect(try row["value"] == 2.0)
      #expect(try row["optional"] as SQLiteValue == .null)
      let asOptional: SQLiteValue? = try row["optional"]
      #expect(asOptional == nil, "a NULL read into an Optional is nil, never .some(.null)")
      #expect(throws: SQLiteError.self, "no Double holds Int64.max exactly: refused, not rounded") {
        _ = try row["i64"] as Double
      }
    }
  }

  @Test func aReadThatDoesNotFitIsRefusedNamingColumnAndSQL() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL =
        "SELECT 1 AS \"one\", 'x' AS \"text\", NULL AS \"nothing\", 2.5 AS \"real\", 2 AS \"two\", 1 AS \"one\""
      let row = try await db.read { tx in try #require(try tx.row(sql)) }
      #expect(
        throws: SQLiteError.noSuchColumn(
          column: "missing", sql: sql.text,
          columns: ["one", "text", "nothing", "real", "two", "one"])
      ) {
        _ = try row["missing"] as Int64
      }
      #expect(throws: SQLiteError.ambiguousColumn(column: "one", sql: sql.text)) {
        _ = try row["one"] as Int64
      }
      #expect(
        throws: SQLiteError.mismatch(
          column: "nothing", sql: sql.text, wanted: "Int64", found: .null)
      ) {
        _ = try row["nothing"] as Int64
      }
      #expect(
        throws: SQLiteError.mismatch(
          column: "text", sql: sql.text, wanted: "Int64", found: .text("x"))
      ) {
        _ = try row["text"] as Int64
      }
      #expect(
        throws: SQLiteError.mismatch(
          column: "real", sql: sql.text, wanted: "Int64?", found: .real(2.5))
      ) {
        _ = try row["real"] as Int64?
      }
      #expect(
        throws: SQLiteError.mismatch(
          column: "two", sql: sql.text, wanted: "Bool", found: .integer(2))
      ) {
        _ = try row["two"] as Bool
      }
      #expect(
        throws: SQLiteError.mismatch(
          column: "two", sql: sql.text, wanted: "String", found: .integer(2))
      ) {
        _ = try row["two"] as String
      }
      #expect(try row["two"] as Double == 2)
      #expect(try row["nothing"] as String? == nil)
      #expect(
        "\(SQLiteError.mismatch(column: "nothing", sql: sql.text, wanted: "Int64", found: .null))"
          .contains("Int64?"))
    }
  }
}

extension ValueTests {
  @Test(arguments: [
    "2026-00-11 14:40:00.123", "2026-12-00 14:40:00.123", "2026-11-31 14:40:00.123",
    "1900-02-29 14:40:00.123", "2026-12-11 24:00:00.000", "2026-12-11 14:60:00.123",
    "2026-12-11 14:40:60.123", "2026-12-11 14:40:00.1 3", "2026-12-11 14:40:00.1:3",
    "1600-12-31 23:59:59.999",
    "2026-12-11 14:40:00.1234", "2026-13-11 14:40:00.123", "2026-12-11 14:40:00 123",
  ])
  func aTextThatNamesNoInstantOfTheStoredFormIsRefusedAsADate(_ text: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT \(text) AS \"at\""
      let row = try #require(try await db.read { tx in try tx.row(sql) })
      #expect(
        throws: SQLiteError.mismatch(
          column: "at", sql: sql.text, wanted: "Date", found: .text(text))
      ) {
        _ = try row["at"] as Date
      }
    }
  }

  @Test func anIntegerDoesNotReadAsADate() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT 1797000000 AS \"at\""
      let row = try #require(try await db.read { tx in try tx.row(sql) })
      #expect(
        throws: SQLiteError.mismatch(
          column: "at", sql: sql.text, wanted: "Date", found: .integer(1_797_000_000))
      ) {
        _ = try row["at"] as Date
      }
    }
  }

  @Test func aRealDoesNotReadAsAnIntThoughItIsWhole() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT 2.0 AS \"r\""
      let row = try #require(try await db.read { tx in try tx.row(sql) })
      #expect(
        throws: SQLiteError.mismatch(column: "r", sql: sql.text, wanted: "Int", found: .real(2))
      ) {
        _ = try row["r"] as Int
      }
      #expect(
        throws: SQLiteError.mismatch(column: "r", sql: sql.text, wanted: "Int?", found: .real(2))
      ) {
        _ = try row["r"] as Int?
      }
    }
  }

  @Test func theLeapDayOfAYearDivisibleBy400ReadsAsADate() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let row = try #require(
        try await db.read { tx in try tx.row("SELECT '2000-02-29 12:00:00.000' AS \"at\"") })
      #expect(try row["at"] as Date == Date(timeIntervalSinceReferenceDate: -306 * 86_400 - 43_200))
    }
  }

  /// A program logs an error's words, and the value may be what its user wrote.
  @Test(arguments: [
    SQLiteValue.text("a private note"), .integer(86_753_090), .real(8675.309),
    .blob(Data("a private note".utf8)),
  ])
  func aMismatchSaysTheKindAndNeverTheValue(_ value: SQLiteValue) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let row = try #require(try await db.read { tx in try tx.row("SELECT \(value) AS \"c\"") })
      let refused = try #require(
        #expect(throws: SQLiteError.self) { _ = try row["c"] as Bool })
      for words in ["\(refused)", refused.localizedDescription] {
        #expect(words.contains("which does not read as Bool"), "it says: \(words)")
        #expect(!words.contains("private"), "it says: \(words)")
        #expect(!words.contains("8675"), "it says: \(words)")
      }
      guard case .mismatch(_, _, _, let found) = refused else {
        Issue.record(
          "row[\"c\"] of \(value), read as a Bool, threw \(refused), want SQLiteError.mismatch")
        return
      }
      #expect(found == value)
    }
  }

  @Test func aTextRefusedAsADateIsToldTheFormADateReads() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let row = try #require(
        try await db.read { tx in try tx.row("SELECT '2026-12-11T14:40:00Z' AS \"at\"") })
      let refused = #expect(throws: SQLiteError.self) { _ = try row["at"] as Date }
      let words = refused?.description ?? ""
      #expect(words.contains("(TEXT YYYY-MM-DD HH:MM:SS.SSS, UTC)"), "it says: \(words)")
    }
  }
}
