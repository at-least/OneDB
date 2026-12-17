import Testing

@testable import OneSQLite

@Suite struct FailureWordsTests {
  /// Failures no test can make SQLite give: what each says is told by its code.
  @Test(arguments: [
    (Int32(7), "read fewer or smaller rows at a time, or give this process more memory"),
    (
      13,
      "free space on the disk the file is on, and on that of the temporary folder, where a VACUUM or the sort of a large result writes"
    ),
    (8, "make the file and its folder writable for this process"),
    (
      11,
      "the file is damaged: restore it from a copy, or take out what can be read with .recover of the sqlite3 program"
    ),
    (26, "something wrote over the file since it was opened: restore it from a copy"),
    (
      10,
      "look at the disk the file is on, and whether something moved or deleted the file or its -wal while it was open"
    ),
  ])
  func aFailureOfTheFileOrTheMemoryIsToldWhatToDoThere(_ code: Int32, _ way: String) {
    let failure = SQLiteFailure(
      code: code, extendedCode: code, message: "M", sql: "S", step: .statement)
    #expect(
      SQLiteError.failed(failure).description == "SQLite failed (\(code)): M, for `S`; \(way)")
  }

  @Test func aFailureOfAVacuumWithNoKnownCauseIsToldToLookAtTheFile() {
    let failure = SQLiteFailure(code: 1, extendedCode: 1, message: "M", sql: "", step: .vacuum)
    #expect(
      SQLiteError.failed(failure).description
        == "SQLite failed (1): M, in vacuum(); SQLite's words above are all that is known: check the file and what else has it open against them"
    )
  }

  @Test func aDamagedFileIsToldAsDamagedOnOpeningToo() {
    let failure = SQLiteFailure(code: 11, extendedCode: 11, message: "M", sql: "", step: .open)
    #expect(
      SQLiteError.cannotOpen(path: "P", failure).description
        == "SQLite cannot open `P` (11): M; the file is damaged: restore it from a copy, or take out what can be read with .recover of the sqlite3 program"
    )
  }
}
