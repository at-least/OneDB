import CSQLite
import Testing

@testable import OneSQLite

@Suite struct ParameterTests {
  @Test(arguments: [
    (names: [":value1", ":value3"], valueCount: 3, want: 2),
    (names: [], valueCount: 2, want: 1),
    (names: [":value3"], valueCount: 3, want: 1),
    (names: [":value1", nil], valueCount: 2, want: 2),
    (names: [":value1", ":name", ":value3"], valueCount: 3, want: 2),
  ])
  func aValueThatIsNoParameterIsNamedTheLowestFirst(
    names: [String?], valueCount: Int, want: Int
  ) {
    let got = SQL.parameterFault(names: names, valueCount: valueCount)
    #expect(
      got == .valueNotAParameter(valueNumber: want),
      "the fault of the names \(names) for \(valueCount) values is \(String(describing: got)), want value \(want) named"
    )
  }

  @Test func valuesStandApartAsParametersNumberedAboveEveryValuesOwn() throws {
    let got = try #require(SQL.valuesApart(in: ["SELECT ", ", ?1 WHERE \"x\" = ", ""]))
    #expect(got.text == "SELECT  ?3 , ?1 WHERE \"x\" =  ?4 ")
    #expect(got.asParameters, "the two values stand apart as NULL, want as parameters")
  }

  @Test func aStatementWithNoValueHasNoneToSetApart() {
    let got = SQL.valuesApart(in: ["SELECT ?1"])
    #expect(got == nil, "the text apart of a statement with no value is \(String(describing: got))")
  }

  @Test func theHighestParameterNumberIsTheLimitOfTheSQLiteLinked() throws {
    var handle: OpaquePointer?
    defer { unsafe sqlite3_close_v2(handle) }
    let code = unsafe sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE, nil)
    try #require(code == SQLITE_OK)
    let limit = unsafe sqlite3_limit(handle, SQLITE_LIMIT_VARIABLE_NUMBER, -1)
    #expect(SQL.highestParameterNumber == Int(limit))
  }

  @Test func halfOfSQLitesParameterNumbersInValuesStillStandApartAsParameters() throws {
    let got = try #require(SQL.valuesApart(in: Array(repeating: ",", count: 16384)))
    #expect(got.asParameters, "16383 values stand apart as NULL, want as parameters")
  }

  @Test func pastHalfOfSQLitesParameterNumbersNULLStandsForEachValue() throws {
    let got = try #require(SQL.valuesApart(in: Array(repeating: ",", count: 16385)))
    #expect(!got.asParameters, "16384 values stand apart as parameters, want as NULL")
    #expect(got.text.prefix(15) == ", NULL , NULL ,")
    #expect(!got.text.contains("?"), "the text apart of 16384 values holds a parameter, want none")
  }

  struct Parameters: Sendable, CustomTestStringConvertible {
    let what: String
    let valueCount: Int
    let names: [String?]
    let namesApart: [String?]?
    var apartAsParameters = true
    let isByHand: Bool

    var testDescription: String { what }
  }

  private func isByHand(_ statement: Parameters) -> Bool {
    SQL.writesAValuesParameterByHand(
      valueCount: statement.valueCount, names: statement.names, namesApart: statement.namesApart,
      apartAsParameters: statement.apartAsParameters)
  }

  @Test(arguments: [
    Parameters(
      what: "no parameter apart", valueCount: 2, names: [":value1", ":value2"],
      namesApart: [], apartAsParameters: false, isByHand: false),
    Parameters(
      what: "a ? apart", valueCount: 2, names: [":value1", ":value2"], namesApart: [nil],
      apartAsParameters: false, isByHand: true),
    Parameters(
      what: "a value's own name apart", valueCount: 2, names: [":value1", ":value2"],
      namesApart: [":value2"], apartAsParameters: false, isByHand: true),
    Parameters(
      what: "a number above the values' own apart", valueCount: 2,
      names: [":value1", ":value2"], namesApart: [nil, nil, "?3"], apartAsParameters: false,
      isByHand: true),
  ])
  func withNULLForEachValueAnyParameterInTheTextApartIsByHand(_ statement: Parameters) {
    let got = isByHand(statement)
    #expect(
      got == statement.isByHand,
      "with \(statement.what), whether a value's parameter is written by hand is \(got), want \(statement.isByHand)"
    )
  }

  /// SQLite takes a statement with a value inside a quoted name only as it is: its text apart is refused.
  @Test(arguments: [
    Parameters(
      what: "every value's name, as many parameters", valueCount: 1, names: [":value1"],
      namesApart: nil, isByHand: true),
    Parameters(
      what: "every value's name in another order", valueCount: 2,
      names: [":value2", ":value1"], namesApart: nil, isByHand: true),
    Parameters(
      what: "one value's name missing", valueCount: 2, names: [":value2"], namesApart: nil,
      isByHand: false),
    Parameters(
      what: "a name that is no value's in place of one", valueCount: 2,
      names: [":value1", ":name"], namesApart: nil, isByHand: false),
    Parameters(
      what: "a parameter more than the values", valueCount: 1, names: [":value1", nil],
      namesApart: nil, isByHand: false),
    Parameters(
      what: "no parameter", valueCount: 1, names: [], namesApart: nil, isByHand: false),
  ])
  func whereTheTextApartIsRefusedEveryValuesNameAmongAsManyParametersIsByHand(
    _ statement: Parameters
  ) {
    let got = isByHand(statement)
    #expect(
      got == statement.isByHand,
      "with \(statement.what), whether a value's parameter is written by hand is \(got), want \(statement.isByHand)"
    )
  }

  @Test(arguments: [
    ["SELECT \"x\" FROM \"t\" ORDER BY ", ""],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY ", ""],
    ["SELECT rank() OVER (PARTITION BY ", ") AS \"r\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" order by ", ""],
    ["SELECT \"x\" FROM \"t\"\nGROUP\n\tBY\n", "\n"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", ", \"x\""],
    ["SELECT \"x\" FROM (SELECT \"x\" FROM \"t\" ORDER BY ", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", ";"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " ASC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " desc"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE NOCASE"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " nulls LAST"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " Limit 1"],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY ", " ORDER BY \"n\""],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY ", " having count(*) > 1"],
    ["SELECT rank() OVER (PARTITION BY ", " ORDER BY \"x\") AS \"r\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" GROUP BY ", " WINDOW \"w\" AS ()"],
    ["SELECT sum(\"x\") OVER (PARTITION BY ", " ROWS 1 PRECEDING) AS \"s\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" GROUP BY ", " UNION SELECT 1"],
  ])
  func aValueThatIsTheWholeFirstTermOfAnOrderingIsNamed(_ pieces: [String]) {
    let got = SQL.orderingValueNumber(in: pieces)
    #expect(
      got == 1, "the value that orders nothing in \(pieces) is \(String(describing: got)), want 1")
  }

  @Test func ofSeveralValuesTheFirstThatOrdersNothingIsNamedByItsNumberAmongThemAll() {
    let got = SQL.orderingValueNumber(
      in: ["SELECT \"x\" FROM \"t\" WHERE \"x\" > ", " GROUP BY ", ", \"x\" ORDER BY ", " DESC"])
    #expect(
      got == 2,
      "of three values, the second after GROUP BY and the third after ORDER BY, the one named is \(String(describing: got)), want 2"
    )
  }

  @Test(arguments: [
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" = ", " ORDER BY \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " = \"x\" DESC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " + \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " || \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " ascending"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " IS NULL"],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" + ", ""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" IS NOT DISTINCT FROM \"BY\" BY ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" -- by name, then\n, ", ""],
  ])
  func aValueThatOrdersSomethingOrStandsElsewhereIsNotNamed(_ pieces: [String]) {
    let got = SQL.orderingValueNumber(in: pieces)
    #expect(
      got == nil,
      "the value that orders nothing in \(pieces) is \(String(describing: got)), want none")
  }

  @Test(arguments: [
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " -- the newest first"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " /* the newest first */"],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY -- by its name\n", ""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" != '--' ORDER BY ", ""],
  ])
  func aValueThatIsTheWholeFirstTermOfAnOrderingIsNamedBeforeACommentOrInParentheses(
    _ pieces: [String]
  ) {
    let got = SQL.orderingValueNumber(in: pieces)
    #expect(
      got == 1, "the value that orders nothing in \(pieces) is \(String(describing: got)), want 1")
  }
}
