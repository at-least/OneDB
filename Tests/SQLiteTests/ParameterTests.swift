// What is wrong with a statement's parameters, asked with their names and the count of values, and no database.
import Testing

@testable import SQLite

@Suite struct ParameterTests {
  @Test func theValuesNamesInTheirOrderAndNoneElseAreNoFault() {
    #expect(SQL.parameterFault(names: [], valueCount: 0) == nil)
    #expect(SQL.parameterFault(names: [":value1"], valueCount: 1) == nil)
    #expect(SQL.parameterFault(names: [":value1", ":value2", ":value3"], valueCount: 3) == nil)
  }

  @Test func aValueThatIsNoParameterIsNamedTheLowestFirst() {
    #expect(
      SQL.parameterFault(names: [":value1", ":value3"], valueCount: 3)
        == .valueNotAParameter(valueNumber: 2))
    #expect(SQL.parameterFault(names: [], valueCount: 2) == .valueNotAParameter(valueNumber: 1))
    #expect(
      SQL.parameterFault(names: [":value3"], valueCount: 3) == .valueNotAParameter(valueNumber: 1))
    // a parameter written by hand stands where the value's would: the value is still the one named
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
    // a value's own name written by hand before its place: every value is there, in another order
    #expect(SQL.parameterFault(names: [":value2", ":value1"], valueCount: 2) == .handParameter)
  }
}
