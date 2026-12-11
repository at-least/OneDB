// The authorizer's answer to each thing a statement being parsed would do, asked with values and no database.
import CSQLite
import Testing

@testable import SQLite

@Suite struct VerdictTests {
  /// A PRAGMA's verdict: its name, its argument and the schema written before it.
  private func pragma(
    _ name: String?, _ argument: String?, schema: String? = nil, mode: ParseMode = .body
  ) -> Verdict {
    Authorizer.verdict(
      action: SQLITE_PRAGMA, first: name, second: argument, schema: schema, mode: mode)
  }

  /// The verdict of an action whose strings are not read.
  private func verdict(_ action: Int32, mode: ParseMode = .body) -> Verdict {
    Authorizer.verdict(action: action, first: nil, second: nil, schema: nil, mode: mode)
  }

  @Test func aBodysReadsAndWritesAreAllowed() {
    for action in [
      SQLITE_READ, SQLITE_SELECT, SQLITE_INSERT, SQLITE_UPDATE, SQLITE_DELETE, SQLITE_FUNCTION,
      SQLITE_DROP_TABLE, SQLITE_DROP_INDEX, SQLITE_ALTER_TABLE,
    ] {
      #expect(verdict(action) == .allow, "action \(action)")
    }
  }

  @Test(arguments: [
    SQLITE_CREATE_INDEX, SQLITE_CREATE_TABLE, SQLITE_CREATE_TRIGGER, SQLITE_CREATE_VIEW,
    SQLITE_CREATE_VTABLE,
  ])
  func aStatementThatMakesSchemaIsAllowedAndNotedWhoeverRunsIt(_ action: Int32) {
    #expect(verdict(action) == .allowMakingSchema)
    #expect(verdict(action, mode: .own) == .allowMakingSchema)
  }

  @Test(arguments: [SQLITE_TRANSACTION, SQLITE_SAVEPOINT])
  func transactionControlIsDeniedToABodyAndAllowedToThePackage(_ action: Int32) {
    #expect(verdict(action) == .deny(.transactionControl))
    #expect(verdict(action, mode: .own) == .allow)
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

  @Test func aPragmaWithNoArgumentIsAllowed() {
    #expect(pragma("foreign_keys", nil) == .allow)
    #expect(pragma("journal_mode", nil) == .allow)
    #expect(pragma("user_version", nil, schema: "temp") == .allow)
    #expect(pragma("defer_foreign_keys", nil) == .allow)
    #expect(pragma(nil, "1") == .allow)
  }

  @Test func aBodySetsItsFilesUserVersionAndNotTheTemporarySchemas() {
    #expect(pragma("user_version", "3") == .allow)
    #expect(pragma("user_version", "3", schema: "main") == .allow)
    #expect(pragma("USER_VERSION", "3") == .allow)
    #expect(pragma("user_version", "3", schema: "temp") == .deny(.connectionSetting))
    #expect(pragma("User_Version", "3", schema: "temp") == .deny(.connectionSetting))
  }

  @Test func settingDeferralIsAllowedAndNoted() {
    #expect(pragma("defer_foreign_keys", "ON") == .allowSettingDeferral)
    #expect(pragma("DEFER_FOREIGN_KEYS", "0") == .allowSettingDeferral)
    #expect(pragma("defer_foreign_keys", "ON", mode: .own) == .allow)
  }

  @Test(arguments: [
    "table_info", "table_xinfo", "table_list", "index_list", "index_info", "index_xinfo",
    "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check", "optimize",
    "incremental_vacuum",
  ])
  func aPragmaWhoseArgumentNamesWhatToReadOrDoIsAllowed(_ name: String) {
    #expect(pragma(name, "t") == .allow)
    #expect(pragma(name.uppercased(), "t") == .allow)
  }

  @Test(arguments: [
    "foreign_keys", "journal_mode", "query_only", "synchronous", "schema_version",
    "writable_schema", "no_such_pragma",
  ])
  func anyOtherPragmaWithAnArgumentIsDeniedToABodyAsAConnectionSetting(_ name: String) {
    #expect(pragma(name, "1") == .deny(.connectionSetting))
    #expect(pragma(name, "1", mode: .own) == .allow)
  }

  @Test func whatFollowsACallsFirstStatementIsDeniedWhateverItIsAndNothingOfItNoted() {
    for action in [
      SQLITE_READ, SQLITE_SELECT, SQLITE_INSERT, SQLITE_CREATE_TABLE, SQLITE_TRANSACTION,
      SQLITE_ATTACH,
    ] {
      #expect(verdict(action, mode: .tail) == .deny(nil), "action \(action)")
    }
    #expect(pragma("defer_foreign_keys", "ON", mode: .tail) == .deny(nil))
    #expect(pragma("user_version", nil, mode: .tail) == .deny(nil))
  }

  @Test func aReportNamesTransactionControlBeforeAConnectionSetting() {
    var report = ParseReport()
    report.note(.allow)
    report.note(.deny(nil))
    #expect(report.refusal == nil && !report.makesSchema && !report.setsDeferral)
    report.note(.allowMakingSchema)
    report.note(.allowSettingDeferral)
    #expect(report.makesSchema && report.setsDeferral)
    report.note(.deny(.connectionSetting))
    #expect(report.refusal == .connectionSetting)
    report.note(.deny(.transactionControl))
    report.note(.deny(.connectionSetting))
    #expect(report.refusal == .transactionControl)
  }
}
