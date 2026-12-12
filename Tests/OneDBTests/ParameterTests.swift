import Testing

@testable import OneDB

@Suite struct ParameterTests {
  @Test func aValueThatIsNoParameterIsNamedTheLowestFirst() {
    #expect(
      SQL.parameterFault(names: [":value1", ":value3"], valueCount: 3)
        == .valueNotAParameter(valueNumber: 2))
    #expect(SQL.parameterFault(names: [], valueCount: 2) == .valueNotAParameter(valueNumber: 1))
    #expect(
      SQL.parameterFault(names: [":value3"], valueCount: 3) == .valueNotAParameter(valueNumber: 1))
    #expect(
      SQL.parameterFault(names: [":value1", nil], valueCount: 2)
        == .valueNotAParameter(valueNumber: 2))
    #expect(
      SQL.parameterFault(names: [":value1", ":name", ":value3"], valueCount: 3)
        == .valueNotAParameter(valueNumber: 2))
  }

  @Test func aParameterBesideEveryValuesOwnIsWrittenByHand() {
    #expect(SQL.parameterFault(names: [nil], valueCount: 0) == .handParameter)
    #expect(SQL.parameterFault(names: [":name"], valueCount: 0) == .handParameter)
    #expect(SQL.parameterFault(names: [":value1", nil], valueCount: 1) == .handParameter)
    #expect(SQL.parameterFault(names: [nil, ":value1"], valueCount: 1) == .handParameter)
    #expect(
      SQL.parameterFault(names: [":value1", ":value2", "?5"], valueCount: 2) == .handParameter)
    #expect(SQL.parameterFault(names: [":value2", ":value1"], valueCount: 2) == .handParameter)
  }

  @Test func valuesStandApartAsParametersNumberedAboveEveryValuesOwn() {
    let got = SQL.valuesApart(in: ["SELECT ", ", ?1 WHERE \"x\" = ", ""])
    #expect(got?.text == "SELECT  ?3 , ?1 WHERE \"x\" =  ?4 ")
    #expect(got?.asParameters == true)
  }

  @Test func aStatementWithNoValueHasNoneToSetApart() {
    #expect(SQL.valuesApart(in: ["SELECT ?1"]) == nil)
  }

  /// 16383 values are numbered up to 32766, SQLite's highest; one more and NULL stands for each.
  @Test func pastHalfOfSQLitesParameterNumbersNULLStandsForEachValue() {
    let half = SQL.highestParameterNumber / 2
    #expect(half == 16383)
    let atHalf = SQL.valuesApart(in: Array(repeating: ",", count: half + 1))
    #expect(atHalf?.asParameters == true)
    #expect(atHalf?.text.hasPrefix(", ?16384 , ?16385 ,") == true)
    #expect(atHalf?.text.hasSuffix(", ?32766 ,") == true)
    let pastHalf = SQL.valuesApart(in: Array(repeating: ",", count: half + 2))
    #expect(pastHalf?.asParameters == false)
    #expect(pastHalf?.text.hasPrefix(", NULL , NULL ,") == true)
    #expect(pastHalf?.text.contains("?") == false)
  }

  private func byHand(
    _ valueCount: Int, names: [String?], apart: [String?]?, asParameters: Bool = true
  ) -> Bool {
    SQL.writesAValuesParameterByHand(
      valueCount: valueCount, names: names, namesApart: apart, apartAsParameters: asParameters)
  }

  @Test func aNumberOrANameOfAValuesOwnInTheTextApartWasWrittenByHand() {
    // `SELECT \(a), \(b)`: the values alone, at their numbers above
    #expect(!byHand(2, names: [":value1", ":value2"], apart: [nil, nil, "?3", "?4"]))
    // `SELECT \(a), ?1`: the first value's number is taken
    #expect(byHand(2, names: [":value1", ":value2"], apart: ["?1", nil, "?3", "?4"]))
    // `SELECT \(a), ?2`, the last of the values' own numbers
    #expect(byHand(2, names: [":value1", ":value2"], apart: [nil, "?2", "?3", "?4"]))
    // `SELECT \(a), :value1`: the name stands after the values' numbers
    #expect(byHand(1, names: [":value1"], apart: [nil, "?2", ":value1"]))
    // `SELECT ?, \(a)` and `SELECT \(a), :name`: neither takes a value's own, and `parameterFault` names both
    #expect(!byHand(1, names: [nil, ":value1"], apart: [nil, "?2"]))
    #expect(!byHand(1, names: [":value1", ":name"], apart: [nil, "?2", ":name"]))
    // every value inside quotes: the text apart has no parameter at all
    #expect(!byHand(2, names: [], apart: []))
  }

  @Test func withNULLForEachValueAnyParameterInTheTextApartWasWrittenByHand() {
    #expect(!byHand(2, names: [":value1", ":value2"], apart: [], asParameters: false))
    #expect(byHand(2, names: [":value1", ":value2"], apart: [nil], asParameters: false))
    #expect(byHand(2, names: [":value1", ":value2"], apart: [":value2"], asParameters: false))
    #expect(
      byHand(2, names: [":value1", ":value2"], apart: [nil, nil, "?3"], asParameters: false))
  }

  @Test func whereTheTextApartIsRefusedEveryValuesNameInTheStatementSaysOneWasWrittenByHand() {
    // a value inside a quoted name SQLite takes only as it is, its name written again as a parameter
    #expect(byHand(1, names: [":value1"], apart: nil))
    #expect(byHand(2, names: [":value2", ":value1"], apart: nil))
    // one value's name missing, and a parameter more than the values: the bind names the first, `parameterFault`
    // the second
    #expect(!byHand(2, names: [":value2"], apart: nil))
    #expect(!byHand(2, names: [":value1", ":name"], apart: nil))
    #expect(!byHand(1, names: [":value1", nil], apart: nil))
    #expect(!byHand(1, names: [], apart: nil))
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
  ])
  func aValueThatIsTheWholeFirstTermOfAnOrderingIsNamed(_ pieces: [String]) {
    let got = SQL.orderingValueNumber(in: pieces)
    #expect(
      got == 1, "the value that orders nothing in \(pieces) is \(String(describing: got)), want 1")
  }

  @Test func theValueNamedIsTheOneThatStandsThereCountedFromOne() {
    let got = SQL.orderingValueNumber(
      in: ["SELECT \"x\" FROM \"t\" WHERE \"x\" > ", " ORDER BY \"x\", ", " GROUP BY ", " DESC"])
    #expect(
      got == 3, "of three values the one after GROUP BY is \(String(describing: got)), want 3")
  }

  @Test(arguments: [
    // no value at all, and a value that stands elsewhere
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" = ", " ORDER BY \"x\""],
    // a value that begins an expression
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " = \"x\" DESC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " + \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " || \"x\""],
    // a word that only begins as one that ends a term does
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " ascending"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " IS NULL"],
    // a later term is not looked at
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" + ", ""],
    // BY after another word, and a word that only ends as ORDER does not count for less
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" IS NOT DISTINCT FROM \"BY\" BY ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER ", ""],
  ])
  func aValueThatOrdersSomethingOrStandsElsewhereIsNotNamed(_ pieces: [String]) {
    let got = SQL.orderingValueNumber(in: pieces)
    #expect(
      got == nil,
      "the value that orders nothing in \(pieces) is \(String(describing: got)), want none")
  }
}
