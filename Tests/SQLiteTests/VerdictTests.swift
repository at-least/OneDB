// The authorizer's answers no statement of a body reaches through SQLite, asked with values and no database.
import CSQLite
import Testing

@testable import SQLite

@Suite struct VerdictTests {
  /// The verdict of an action whose strings are not read.
  private func verdict(_ action: Int32, mode: ParseMode = .body) -> Verdict {
    Authorizer.verdict(action: action, first: nil, second: nil, schema: nil, mode: mode)
  }

  @Test(arguments: [
    SQLITE_CREATE_INDEX, SQLITE_CREATE_TABLE, SQLITE_CREATE_TRIGGER, SQLITE_CREATE_VIEW,
    SQLITE_CREATE_VTABLE,
  ])
  func aStatementThatMakesSchemaIsAllowedAndNotedWhoeverRunsIt(_ action: Int32) {
    #expect(verdict(action) == .allowMakingSchema)
    #expect(verdict(action, mode: .own) == .allowMakingSchema)
  }

  @Test(arguments: [
    SQLITE_ATTACH, SQLITE_DETACH, SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE,
    SQLITE_CREATE_TEMP_TRIGGER, SQLITE_CREATE_TEMP_VIEW, SQLITE_DROP_TEMP_INDEX,
    SQLITE_DROP_TEMP_TABLE, SQLITE_DROP_TEMP_TRIGGER, SQLITE_DROP_TEMP_VIEW,
  ])
  func attachingDetachingAndAnythingTemporaryAreDeniedToABodyAsAConnectionSetting(_ action: Int32) {
    #expect(verdict(action) == .deny(.connectionSetting))
    #expect(verdict(action, mode: .own) == .allow)
  }

  /// SQLite ends a parse at its first denial, so no statement shows this order: the report keeps it all the same.
  @Test func aReportNamesTransactionControlBeforeAConnectionSetting() {
    var report = ParseReport()
    report.note(.deny(.connectionSetting))
    report.note(.deny(.transactionControl))
    report.note(.deny(.connectionSetting))
    #expect(report.refusal == .transactionControl)
  }
}
