// The check over sources written for it: each kind of statement it prepares, refuses or lists, by file and line.
import Foundation
import SwiftSQLite
import SwiftSQLiteCheck
import Testing

/// A folder of the test's own under .build, removed after `body`.
func withScratch<T>(_ body: (URL) async throws -> T) async throws -> T {
  let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let folder = root.appending(path: ".build/test-scratch/\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  return try await body(folder)
}

/// The sources checked: line numbers are counted from the first line after the opening quotes.
let good = #"""
  import SwiftSQLite

  private let headColumns: SQL = #"w."id" AS "write_id", w."at""#

  enum Stories {
    static let named: SQL = "SELECT \"id\" FROM \"stories\" WHERE \"name\" = \(1)"
    static func olderThan(_ at: Int64) -> SQL { "w.\"at\" < \(at)" }

    static func all(_ tx: SQLiteWriteTx, ids: [Int64], name: String?, at: Int64) throws {
      try tx.execute("UPDATE \"stories\" SET \"name\" = \(name) WHERE \"id\" IN (\(ids))")
      let id = try tx.insert("INSERT INTO \"stories\" (\"name\", \"at\") VALUES (\(name), \(at))")
      _ = try tx.rows(
        """
        SELECT s."name", \(sql: headColumns) FROM "stories" AS s
          JOIN "writes" AS w ON w."story_id" = s."id"
          WHERE s."id" = \(id) AND \(sql: Self.olderThan(at))
          ORDER BY w."at" LIMIT \(literal: 10)
        """)
      _ = try tx.row(Stories.named)
      _ = try tx.rows("SELECT count(*) AS \"n\" FROM \(identifier: "stories")")
      try tx.execute("CREATE TABLE \"stories\" (\"id\" INTEGER PRIMARY KEY) STRICT")
      try tx.execute(SQL(trusted: "PRAGMA user_version = " + String(at)))
    }
  }
  """#

let bad = #"""
  import SwiftSQLite

  func broken(_ tx: SQLiteWriteTx, table: String, part: SQL, id: Int64) throws {
    try tx.execute("UPDATE \"stories\" SET \"nmae\" = \(id)")
    _ = try tx.rows("SELECT \"id\" FORM \"stories\"")
    try tx.execute("SELECT \"id\" FROM \"stories\"")
    _ = try tx.row("DELETE FROM \"stories\" WHERE \"id\" = \(id)")
    try tx.execute("DELETE FROM \"stories\" WHERE \"id\" = ? AND \"at\" = \(id)")
    try tx.execute("DELETE FROM \"stories\"; DELETE FROM \"writes\"")
    try tx.execute("COMMIT")
    try tx.execute("UPDATE \"stories\" SET \"name\" = \"draft\"")
    try tx.execute("DELETE FROM \(identifier: table)")
    try tx.execute("DELETE FROM \"stories\" WHERE \(sql: part)")
    try tx.execute(missing)
    try tx.execute("DELETE FROM \"stories\" WHERE \(sql: misnamed)")
  }
  let misnamed: SQL = "\"nmae\" = \(1)"
  """#

@Suite struct StatementCheckTests {
  func report(_ sources: [String: String]) async throws -> (SQLStatementReport, String) {
    try await withScratch { folder in
      let path = folder.appending(path: "schema.db").path
      let db = try SQLiteDatabase(path: path)
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"stories\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT, \"at\" INTEGER) STRICT"
        )
        try tx.execute(
          "CREATE TABLE \"writes\" (\"id\" INTEGER PRIMARY KEY, \"story_id\" INTEGER NOT NULL, \"at\" INTEGER) STRICT"
        )
        try tx.execute("INSERT INTO \"stories\" (\"name\") VALUES ('kept')")
      }
      let sourcesFolder = folder.appending(path: "Sources/Store")
      try FileManager.default.createDirectory(at: sourcesFolder, withIntermediateDirectories: true)
      for (name, text) in sources {
        try Data(text.utf8).write(to: sourcesFolder.appending(path: name))
      }
      let report = try await checkSQLStatements(
        inSwiftSourcesUnder: [sourcesFolder.path], againstDatabaseAt: path)
      let kept: Int64? = try await db.read { tx in
        try tx.row("SELECT count(*) AS \"n\" FROM \"stories\"")?["n"]
      }
      #expect(kept == 1, "the check ran a statement")
      return (report, sourcesFolder.path)
    }
  }

  @Test func statementsTheSchemaTakesAreAllPrepared() async throws {
    let (report, _) = try await report(["Good.swift": good])
    #expect(report.findings == [])
    #expect(report.unchecked == [])
    #expect(report.checked == 6, "every call but the trusted one")
  }

  @Test func eachRefusalNamesItsFileLineAndTheFix() async throws {
    let (report, folder) = try await report(["Bad.swift": bad, "Good.swift": good])
    let lines = report.findings.map { finding in
      "\(finding.file.dropFirst(folder.count + 1)):\(finding.line):\(finding.column) \(finding.message)"
    }
    #expect(
      lines == [
        "Bad.swift:4:18 SQLite failed (1): no such column: nmae, for `UPDATE \"stories\" SET \"nmae\" = NULL`",
        "Bad.swift:5:19 SQLite failed (1): near \"\"stories\"\": syntax error, for `SELECT \"id\" FORM \"stories\"`",
        "Bad.swift:6:18 `SELECT \"id\" FROM \"stories\"` returns rows: read them with tx.rows or tx.row, not execute or insert",
        "Bad.swift:7:18 `DELETE FROM \"stories\" WHERE \"id\" = NULL` returns no rows: run it with tx.execute or tx.insert, not rows or row",
        "Bad.swift:8:18 `DELETE FROM \"stories\" WHERE \"id\" = ? AND \"at\" = NULL` has 2 parameters and 1 interpolated values: write each value where it goes as \\(value), never a ? by hand",
        "Bad.swift:9:18 more than one statement in one call: `DELETE FROM \"stories\"; DELETE FROM \"writes\"`; call execute once per statement",
        "Bad.swift:10:18 a body may not begin, commit, roll back or make a savepoint: `COMMIT`; write's transaction ends with the body, and a throw rolls it back",
        "Bad.swift:11:18 SQLite failed (1): no such column: \"draft\" - should this be a string literal in single-quotes?, for `UPDATE \"stories\" SET \"name\" = \"draft\"`",
        "Bad.swift:15:18 SQLite failed (1): no such column: \"nmae\" - should this be a string literal in single-quotes?, for `DELETE FROM \"stories\" WHERE \"nmae\" = NULL`",
      ])
    let unchecked = report.unchecked.map { "\($0.line):\($0.column) \($0.reason)" }
    #expect(
      unchecked == [
        "12:18 `\\(identifier: table)` names a table or column known only when the program runs",
        "13:18 `part` is no `let part: SQL = \"…\"` nor a function returning SQL from one literal in these sources",
        "14:18 `missing` is no `let missing: SQL = \"…\"` nor a function returning SQL from one literal in these sources",
      ])
    #expect(report.checked == 15)
  }

  @Test func aNameTwoSQLValuesShareIsNotGuessed() async throws {
    let twice = #"""
      enum A { static let pick: SQL = "SELECT 1 AS \"x\"" }
      enum B { static let pick: SQL = "SELECT 2 AS \"x\"" }
      func run(_ tx: SQLiteReadTx) throws { _ = try tx.rows(A.pick) }
      """#
    let (report, _) = try await report(["Twice.swift": twice])
    #expect(report.unchecked.map(\.reason) == ["2 SQL values of these sources are named `pick`"])
  }
}
