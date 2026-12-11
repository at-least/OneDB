// Values in and out: GRDB's date form both ways, typed reads that refuse what does not fit, binds of every kind.
import Foundation
import Testing

@testable import SwiftSQLite

/// A time column as a schema would constrain it: TEXT holding exactly the stored form.
let timeTable: SQL = """
  CREATE TABLE "times" ("at" TEXT NOT NULL CHECK (strftime('%Y-%m-%d %H:%M:%f', "at") IS "at")) STRICT
  """

@Suite struct ValueTests {
  /// Every line of the goldens, made by GRDB 7.12.1: a Date's bits,
  /// GRDB's text for it, and the bits of the Date GRDB reads back from that text.
  @Test func aDateIsWrittenAndReadAsGRDBDoes() throws {
    let url = try #require(
      Bundle.module.url(forResource: "Goldens/grdb-dates", withExtension: "tsv"))
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    #expect(lines.count == 9009)
    var written = 0
    var read = 0
    for line in lines {
      let fields = line.split(separator: "\t").map(String.init)
      let date = Date(
        timeIntervalSinceReferenceDate: Double(
          bitPattern: try #require(UInt64(fields[0], radix: 16))))
      if try date.sqliteValue != .text(fields[1]) { written += 1 }
      let back = Date(sqliteValue: .text(fields[1]))?.timeIntervalSinceReferenceDate.bitPattern
      if back != UInt64(fields[2], radix: 16) { read += 1 }
    }
    #expect(written == 0, "Dates written otherwise than GRDB")
    #expect(read == 0, "texts read back otherwise than GRDB")
  }

  @Test func aStoredTimePassesAColumnsCheckOfItsFormAndReadsBackEqual() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let made = try #require(Date(sqliteValue: .text("2026-12-11 14:40:00.123")))
      let back: Date = try await db.write { tx in
        try tx.execute(timeTable)
        try tx.execute("INSERT INTO \"times\" (\"at\") VALUES (\(made))")
        return try #require(try tx.row("SELECT \"at\" FROM \"times\""))["at"]
      }
      #expect(back == made)
      #expect(
        back.timeIntervalSinceReferenceDate.bitPattern
          == made.timeIntervalSinceReferenceDate.bitPattern)
    }
  }

  @Test func aTimeOutsideItsYearsOrShapeIsRefused() async throws {
    let early = Date(timeIntervalSinceReferenceDate: -12_622_780_800.001)
    #expect(throws: SQLiteError.dateOutOfRange(early, sql: "", valueNumber: 0)) {
      try early.sqliteValue
    }
    let late = Date(timeIntervalSinceReferenceDate: 252_423_993_600)
    #expect(throws: SQLiteError.dateOutOfRange(late, sql: "", valueNumber: 0)) {
      try late.sqliteValue
    }
    for text in [
      "2026-12-11T14:40:00.123Z", "2026-12-11 14:40:00", "2026-02-30 00:00:00.000",
      "2026-12-11 24:00:00.000",
      "1600-12-31 23:59:59.999", "2026-12-11 14:40:00.1234",
    ] {
      #expect(Date(sqliteValue: .text(text)) == nil, "\(text)")
    }
    #expect(Date(sqliteValue: .integer(1_797_000_000)) == nil)
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      // the column's CHECK refuses the text, and a table without it gives it to a read, which refuses it as a Date
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute(timeTable)
          try tx.execute("INSERT INTO \"times\" (\"at\") VALUES ('2026-12-11T14:40:00.123Z')")
        }
      }
      if case .constraint = refused {} else { Issue.record("\(String(describing: refused))") }
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"loose\" (\"at\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"loose\" (\"at\") VALUES ('2026-12-11T14:40:00.123Z')")
      }
      let sql: SQL = "SELECT \"at\" FROM \"loose\""
      await #expect(
        throws: SQLiteError.mismatch(
          column: "at", sql: sql.text, wanted: Date.sqliteTypeName,
          found: .text("2026-12-11T14:40:00.123Z"))
      ) {
        _ = try await db.read { tx -> Date in try #require(try tx.row(sql))["at"] }
      }
    }
  }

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
