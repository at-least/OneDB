import Testing

@testable import SQLite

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
}
