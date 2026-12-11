// Values in and out: GRDB's date form both ways, typed reads that refuse what does not fit, binds of every kind.
import Foundation
import TestSupport
import Testing

@testable import SQLite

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
}
