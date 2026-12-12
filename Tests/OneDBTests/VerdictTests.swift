import CSQLite
import Testing

@testable import OneDB

@Suite struct VerdictTests {
  private func verdict(_ action: Int32, mode: ParseMode) -> Verdict {
    Authorizer.verdict(
      action: action, pragmaName: nil, pragmaArgument: nil, schema: nil, mode: mode)
  }

  @Test(
    arguments: [
      SQLITE_CREATE_INDEX, SQLITE_CREATE_TABLE, SQLITE_CREATE_TRIGGER, SQLITE_CREATE_VIEW,
      SQLITE_CREATE_VTABLE,
    ], [ParseMode.body, .own])
  func aStatementThatMakesSchemaIsAllowedAndNotedWhoeverRunsIt(_ action: Int32, mode: ParseMode) {
    let got = verdict(action, mode: mode)
    #expect(
      got == .allowMakingSchema,
      "the verdict on action \(action) for \(mode) is \(got), want .allowMakingSchema")
  }

  @Test(arguments: [
    SQLITE_ATTACH, SQLITE_DETACH, SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE,
    SQLITE_CREATE_TEMP_TRIGGER, SQLITE_CREATE_TEMP_VIEW, SQLITE_DROP_TEMP_INDEX,
    SQLITE_DROP_TEMP_TABLE, SQLITE_DROP_TEMP_TRIGGER, SQLITE_DROP_TEMP_VIEW,
  ])
  func attachingDetachingAndAnythingTemporaryAreDeniedToABodyAsAConnectionSetting(_ action: Int32) {
    let got = verdict(action, mode: .body)
    #expect(
      got == .deny(.connectionSetting),
      "the verdict on action \(action) for a body is \(got), want .deny(.connectionSetting)")
  }

  /// A text after a call's first statement is parsed only to learn whether it holds a statement: nothing of it may
  /// act, and what it was denied for is no refusal of the call's.
  @Test(arguments: [
    SQLITE_SELECT, SQLITE_READ, SQLITE_INSERT, SQLITE_PRAGMA, SQLITE_CREATE_TABLE,
    SQLITE_TRANSACTION, SQLITE_ATTACH, SQLITE_CREATE_TEMP_TABLE,
  ])
  func everyActionOfTheTextAfterTheFirstStatementIsDeniedAndNamesNoRefusal(_ action: Int32) {
    let got = verdict(action, mode: .tail)
    #expect(
      got == .deny(nil), "the verdict on action \(action) for .tail is \(got), want .deny(nil)")
  }
}
