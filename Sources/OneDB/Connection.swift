import CSQLite
import Foundation

enum ParseMode {
  case body
  case own
  case tail
}

enum ParseRefusal: Equatable {
  case transactionControl
  case connectionSetting
}

enum Verdict: Equatable {
  case allow
  case allowMakingSchema
  case deny(ParseRefusal?)
}

struct ParseReport {
  var refusal: ParseRefusal?
  var makesSchema = false

  mutating func note(_ verdict: Verdict) {
    switch verdict {
    case .allow, .deny(nil): break
    case .allowMakingSchema: makesSchema = true
    case .deny(let denied?): if refusal != .transactionControl { refusal = denied }
    }
  }
}

final class Authorizer {
  fileprivate var parse: (mode: ParseMode, report: ParseReport)?
  /// The rules for a parse SQLite starts outside `prepare`: a statement prepared again at its step after the schema
  /// changed, the statements VACUUM runs inside its step (an ATTACH among them), the PRAGMA behind a
  /// `pragma_table_info('t')` read, and `writesAParameterByHand`'s parse.
  fileprivate var steppingMode = ParseMode.body

  private static let temporarySchemaActions: Set<Int32> = [
    SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE, SQLITE_CREATE_TEMP_TRIGGER,
    SQLITE_CREATE_TEMP_VIEW, SQLITE_DROP_TEMP_INDEX, SQLITE_DROP_TEMP_TABLE,
    SQLITE_DROP_TEMP_TRIGGER, SQLITE_DROP_TEMP_VIEW,
  ]

  private static let pragmasWithArgument: Set<String> = [
    "user_version", "table_info", "table_xinfo", "table_list", "index_list",
    "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "integrity_check",
    "quick_check", "optimize", "incremental_vacuum",
  ]

  /// Whether a parse in `mode` may go on to `action`, one of SQLite's authorizer codes. Of a PRAGMA `pragmaName` is
  /// its name as written, `pragmaArgument` its argument and `schema` the schema written before its name, each nil
  /// with none; of any other action all three are nil.
  static func verdict(
    action: Int32, pragmaName: String?, pragmaArgument: String?, schema: String?, mode: ParseMode
  ) -> Verdict {
    if mode == .tail { return .deny(nil) }
    if action == SQLITE_CREATE_INDEX || action == SQLITE_CREATE_TABLE
      || action == SQLITE_CREATE_TRIGGER || action == SQLITE_CREATE_VIEW
      || action == SQLITE_CREATE_VTABLE
    {
      return .allowMakingSchema
    }
    let control = action == SQLITE_TRANSACTION || action == SQLITE_SAVEPOINT
    let setting =
      action == SQLITE_ATTACH || action == SQLITE_DETACH || temporarySchemaActions.contains(action)
    guard control || setting || action == SQLITE_PRAGMA, mode != .own else { return .allow }
    if control { return .deny(.transactionControl) }
    if !setting {
      guard pragmaArgument != nil, let pragmaName else { return .allow }
      let pragma = pragmaName.lowercased()
      // the temporary schema's version would stay on this connection alone
      if pragma == "user_version", schema == "temp" { return .deny(.connectionSetting) }
      if pragmasWithArgument.contains(pragma) { return .allow }
    }
    return .deny(.connectionSetting)
  }
}

private let authorize:
  @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
  ) -> Int32 = { box, action, name, argument, schema, _ in
    guard let box else { return SQLITE_OK }
    let authorizer = Unmanaged<Authorizer>.fromOpaque(box).takeUnretainedValue()
    // only a PRAGMA's strings are converted: every column read calls this
    let isPragma = action == SQLITE_PRAGMA
    let verdict = Authorizer.verdict(
      action: action,
      pragmaName: isPragma ? name.map { String(cString: $0) } : nil,
      pragmaArgument: isPragma ? argument.map { String(cString: $0) } : nil,
      schema: isPragma ? schema.map { String(cString: $0) } : nil,
      mode: authorizer.parse?.mode ?? authorizer.steppingMode)
    authorizer.parse?.report.note(verdict)
    if case .deny = verdict { return SQLITE_DENY }
    return SQLITE_OK
  }

/// One SQLite connection and the statements it keeps prepared. Confined to one thread at a time: the opener's until
/// its lane's thread starts, then that thread's alone.
final class Connection: @unchecked Sendable {
  private let handle: OpaquePointer
  private let authorizer = Authorizer()

  static let keptLimit = 128
  private static let sqliteHighestParameterNumber = 32766
  private var kept: [String: (statement: OpaquePointer, used: UInt64, makesSchema: Bool)] = [:]
  private var used: UInt64 = 0
  /// The package's own statements, kept prepared. Apart from `kept`: these were prepared with transaction control
  /// allowed, and a body's `COMMIT` meets the authorizer, never one of these.
  private var ownKept: [String: OpaquePointer] = [:]
  var keptCount: Int { kept.count }
  func keeps(_ sql: String) -> Bool { kept[sql] != nil }

  private static func refusedToOpen(_ path: String, saying words: String) -> SQLiteError {
    .cannotOpen(
      path: path,
      SQLiteFailure(
        code: SQLITE_MISUSE, extendedCode: SQLITE_MISUSE, message: words, sql: "", step: .openCheck)
    )
  }

  init(path: String, writer: Bool, busyTimeout: Duration) throws(SQLiteError) {
    // `:memory:` and the empty path would give each connection a database of its own
    guard !path.isEmpty, path != ":memory:" else {
      throw Self.refusedToOpen(
        path, saying: "the path names no file: give the path of a file on disk")
    }
    // C would end the path at a NUL, and open the file named by what stands before it
    guard !path.utf8.contains(0) else {
      throw Self.refusedToOpen(
        path, saying: "the path holds a NUL character: give the path of a file on disk")
    }
    var opened: OpaquePointer?
    let flags =
      (writer ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READWRITE)
      | SQLITE_OPEN_NOMUTEX
      | SQLITE_OPEN_EXRESCODE
    let code = sqlite3_open_v2(path, &opened, flags, nil)
    guard code == SQLITE_OK, let opened else {
      let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
      sqlite3_close_v2(opened)
      throw .cannotOpen(
        path: path,
        SQLiteFailure(code: code & 0xff, extendedCode: code, message: message, sql: "", step: .open)
      )
    }
    handle = opened
    let box = Unmanaged.passUnretained(authorizer).toOpaque()
    sqlite3_set_authorizer(handle, authorize, box)
    let timeout = busyTimeout.components
    sqlite3_busy_timeout(
      handle, Int32(clamping: timeout.seconds * 1000 + timeout.attoseconds / 1_000_000_000_000_000))
    do throws(SQLiteError) {
      if writer {
        let mode = try pragma("PRAGMA journal_mode = WAL", during: .open)
        // SQLite opens a file it may not write for reading alone, and says so only at the first write
        guard sqlite3_db_readonly(handle, "main") == 0 else {
          throw Self.refusedToOpen(
            path, saying: "this process may read the file but not write it: make the file writable")
        }
        guard mode == "wal" else {
          throw Self.refusedToOpen(
            path,
            saying:
              "the file stays in journal mode \(mode) after asking for WAL: give a writable file on a local disk"
          )
        }
      }
      if !writer { try control("PRAGMA query_only = ON", during: .open) }
    } catch {
      // with the statements it kept: a connection is not released while one of its statements lives
      close()
      // SQLite reads the file at its first statement: what that finds (no database, no permission) is the file's
      switch error {
      case .failed(let cause), .busy(let cause): throw .cannotOpen(path: path, cause)
      default: break
      }
      throw error
    }
  }

  func forgetKept() {
    for entry in kept.values { sqlite3_finalize(entry.statement) }
    kept = [:]
  }

  func close() {
    forgetKept()
    for statement in ownKept.values { sqlite3_finalize(statement) }
    ownKept = [:]
    sqlite3_close_v2(handle)
  }

  private func statement(for sql: String, pieces: [String]) throws(SQLiteError)
    -> (statement: OpaquePointer, makesSchema: Bool)
  {
    used += 1
    if let found = kept[sql] {
      kept[sql] = (found.statement, used, found.makesSchema)
      return (found.statement, found.makesSchema)
    }
    let (made, makesSchema) = try makeStatement(sql, pieces: pieces)
    if kept.count >= Self.keptLimit, let oldest = kept.min(by: { $0.value.used < $1.value.used }) {
      sqlite3_finalize(oldest.value.statement)
      kept[oldest.key] = nil
    }
    kept[sql] = (made, used, makesSchema)
    return (made, makesSchema)
  }

  /// Parses `sql` anew, against the schema as it stands, and refuses what its text alone shows; the caller owns the
  /// statement.
  private func makeStatement(_ sql: String, pieces: [String]) throws(SQLiteError)
    -> (statement: OpaquePointer, makesSchema: Bool)
  {
    let parsed = prepare(sql, as: .body)
    let made = try parsed.statement.get()
    do throws(SQLiteError) {
      if writesAParameterByHand(pieces, in: made) { throw .handParameter(sql: sql) }
      try checkParameters(of: made, sql: sql, valueCount: pieces.count - 1)
      // after the parameters: a value inside quotes or a comment is told that
      if let valueNumber = SQL.orderingValueNumber(in: pieces) {
        throw .valueOrdersNothing(sql: sql, valueNumber: valueNumber)
      }
    } catch {
      sqlite3_finalize(made)
      throw error
    }
    return (made, parsed.report.makesSchema)
  }

  /// Whether the text holds a parameter the caller wrote by hand beside its values' own. A `?1` takes the first
  /// value, and a value's own name written again is that value's parameter: `made`'s
  /// parameters show neither, so the text is parsed again with each value under a number above all of theirs.
  private func writesAParameterByHand(_ pieces: [String], in made: OpaquePointer) -> Bool {
    let valueCount = pieces.count - 1
    guard valueCount > 0 else { return false }
    // past half of SQLite's parameter numbers the values cannot be moved above themselves: NULL stands in each
    // one's place, so that any parameter left in the text was written by hand
    let movable = valueCount * 2 <= Self.sqliteHighestParameterNumber
    var apart = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() {
      apart += (movable ? " ?\(valueCount + n + 1) " : " NULL ") + piece
    }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    // not through `prepare`: the text is `made`'s own but for its parameters, so its parse is answered as a body's
    // (`Authorizer.steppingMode`) and has nothing new to report
    guard sqlite3_prepare_v3(handle, apart, -1, 0, &statement, nil) == SQLITE_OK else {
      // the statement stands only with a value's name in it: a value is part of a quoted name. With every value's
      // parameter there all the same, one of them was written by hand; with one missing, the bind names it
      return sqlite3_bind_parameter_count(made) == valueCount
        && (1...valueCount).allSatisfy {
          sqlite3_bind_parameter_index(made, SQL.parameter($0)) != 0
        }
    }
    guard movable else { return sqlite3_bind_parameter_count(statement) > 0 }
    return (1...valueCount).contains {
      sqlite3_bind_parameter_name(statement, Int32($0)) != nil
        || sqlite3_bind_parameter_index(statement, SQL.parameter($0)) != 0
    }
  }

  private func ownStatement(for sql: String) throws(SQLiteError) -> OpaquePointer {
    if let found = ownKept[sql] { return found }
    let made = try prepare(sql, as: .own).statement.get()
    ownKept[sql] = made
    return made
  }

  /// Readies `statement` for its next use: one not reset holds its connection's read of the file open.
  private func rest(_ statement: OpaquePointer) {
    sqlite3_reset(statement)
    sqlite3_clear_bindings(statement)
  }

  var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

  private func steppingOwn<T>(
    _ sql: String, _ steps: (OpaquePointer) throws(SQLiteError) -> T
  ) throws(SQLiteError) -> T {
    let statement = try ownStatement(for: sql)
    authorizer.steppingMode = .own
    defer { authorizer.steppingMode = .body }
    defer { rest(statement) }
    return try steps(statement)
  }

  /// A failure of the package's own statement names its step and no statement: the caller wrote none of it.
  private static func naming(_ step: SQLiteStep, in error: SQLiteError) -> SQLiteError {
    func own(_ cause: SQLiteFailure) -> SQLiteFailure {
      SQLiteFailure(
        code: cause.code, extendedCode: cause.extendedCode, message: cause.message, sql: "",
        step: step)
    }
    return switch error {
    case .busy(let cause): .busy(own(cause))
    case .constraint(let cause): .constraint(own(cause))
    case .failed(let cause): .failed(own(cause))
    default: error
    }
  }

  func control(_ sql: String, during step: SQLiteStep) throws(SQLiteError) {
    do throws(SQLiteError) {
      try steppingOwn(sql) { statement throws(SQLiteError) in
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW { code = sqlite3_step(statement) }
        guard code == SQLITE_DONE else { throw failure(code, for: sql) }
      }
    } catch {
      throw Self.naming(step, in: error)
    }
  }

  func pragma(_ sql: String, during step: SQLiteStep) throws(SQLiteError) -> String {
    try answer(of: sql, during: step)[0]
  }

  /// Copies the log into the file as far as no read under way still needs it; whether that was all of it.
  func checkpoint(during step: SQLiteStep) throws(SQLiteError) -> Bool {
    // PASSIVE: any other kind waits, with every write queued behind it, for a read under way
    let answer = try answer(of: "PRAGMA wal_checkpoint(PASSIVE)", during: step)
    return answer[0] == "0" && answer[1] == answer[2]
  }

  private func answer(of sql: String, during step: SQLiteStep) throws(SQLiteError) -> [String] {
    do throws(SQLiteError) {
      return try steppingOwn(sql) { statement throws(SQLiteError) in
        let code = sqlite3_step(statement)
        // SQLite's error is read only where SQLite failed: a PRAGMA that answers nothing is the package's mistake
        guard code == SQLITE_ROW || code == SQLITE_DONE else { throw failure(code, for: sql) }
        guard code == SQLITE_ROW else { preconditionFailure("\(sql) gave no answer") }
        return (0..<sqlite3_column_count(statement)).map {
          guard let text = sqlite3_column_text(statement, $0) else {
            preconditionFailure("\(sql) answered NULL")
          }
          return String(cString: text)
        }
      }
    } catch {
      throw Self.naming(step, in: error)
    }
  }

  func rollbackIfOpen() {
    guard isInTransaction else { return }
    // a ROLLBACK's own failure still ends the transaction; one that did not would hand the next call an open one
    var refusal = ""
    do { try control("ROLLBACK", during: .commit) } catch { refusal = ": \(error)" }
    precondition(!isInTransaction, "SQLite kept a transaction open after ROLLBACK\(refusal)")
  }

  /// Turns foreign key enforcement back on, and crashes where SQLite does not. A connection left without enforcement
  /// would take every later write's broken reference in silence: that is no state to go on in.
  func enforceForeignKeys() {
    let state: String
    do {
      try control("PRAGMA foreign_keys = ON", during: .commit)
      state = try pragma("PRAGMA foreign_keys", during: .commit)
    } catch {
      preconditionFailure("foreign keys could not be turned back on: \(error)")
    }
    precondition(state == "1", "SQLite left foreign keys off")
  }

  func foreignKeyViolations() throws(SQLiteError) -> [SQLiteForeignKeyViolation] {
    let sql =
      "SELECT \"table\", \"rowid\", \"parent\" FROM pragma_foreign_key_check LIMIT \(SQLiteForeignKeyViolation.listLimit)"
    do throws(SQLiteError) {
      return try rows(sql, binding: [], readOnly: false, atMostOne: false, oneColumn: false).map {
        row throws(SQLiteError) in
        SQLiteForeignKeyViolation(
          table: try row["table"], rowID: try row["rowid"], parent: try row["parent"])
      }
    } catch {
      throw Self.naming(.foreignKeyCheck, in: error)
    }
  }

  func execute(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String]? = nil,
    notes: WriteNotes? = nil
  ) throws(SQLiteError) -> Int {
    let before = sqlite3_total_changes64(handle)
    let (statement, makesSchema) = try statement(for: sql, pieces: pieces ?? [sql])
    defer { rest(statement) }
    guard sqlite3_column_count(statement) == 0 else {
      throw .wrongCall(sql: sql, returnsRows: true)
    }
    try bind(binds, to: statement, sql: sql)
    let code = sqlite3_step(statement)
    guard code == SQLITE_DONE else { throw failure(code, for: sql) }
    // written `temp.name` with no TEMP, a table, a view or a trigger is made temporary and the authorizer is told
    // of an ordinary one: what the statement left in the temporary schema shows it
    if makesSchema {
      let temporary = "SELECT 1 AS \"made\" FROM sqlite_temp_schema LIMIT 1"
      if try !rows(temporary, binding: [], readOnly: false, atMostOne: false, oneColumn: true)
        .isEmpty
      {
        if let notes, notes.madeTemporary == nil { notes.madeTemporary = sql }
        throw .connectionSetting(sql: sql)
      }
    }
    // SQLite's count stays an earlier statement's after one that is no INSERT, UPDATE or DELETE: such a one leaves
    // the total as it was
    return sqlite3_total_changes64(handle) == before ? 0 : Int(sqlite3_changes64(handle))
  }

  func rows(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String]? = nil,
    readOnly: Bool,
    atMostOne: Bool,
    oneColumn: Bool
  ) throws(SQLiteError) -> [SQLiteRow] {
    let statement = try statement(for: sql, pieces: pieces ?? [sql]).statement
    defer { rest(statement) }
    if readOnly && sqlite3_stmt_readonly(statement) == 0 { throw .writeInRead(sql: sql) }
    guard sqlite3_column_count(statement) > 0 else {
      throw .wrongCall(sql: sql, returnsRows: false)
    }
    if oneColumn && sqlite3_column_count(statement) != 1 {
      throw .notOneColumn(sql: sql, columns: columnNames(of: statement))
    }
    try bind(binds, to: statement, sql: sql)
    var columns: Columns?
    var rows: [SQLiteRow] = []
    while true {
      let code = sqlite3_step(statement)
      if code == SQLITE_DONE { return rows }
      guard code == SQLITE_ROW else { throw failure(code, for: sql) }
      if atMostOne && !rows.isEmpty { throw .severalRows(sql: sql) }
      // read once the statement has run: SQLite prepares a kept statement again when the schema changed since, and
      // a `SELECT *` then has the table's columns of now
      let shared =
        columns
        ?? Columns(
          sql: sql,
          names: columnNames(of: statement))
      columns = shared
      var values: [SQLiteValue] = []
      for (i, name) in shared.names.enumerated() {
        guard let value = value(in: statement, column: Int32(i)) else {
          throw .notUTF8(column: name, sql: sql)
        }
        values.append(value)
      }
      rows.append(SQLiteRow(columns: shared, values: values))
    }
  }

  private func prepare(_ sql: String, as mode: ParseMode) -> (
    statement: Result<OpaquePointer, SQLiteError>, report: ParseReport
  ) {
    let text = sql.utf8CString
    guard !text.dropLast().contains(0) else {
      return (.failure(.nulInSQL(sql: sql)), ParseReport())
    }
    var report = ParseReport()
    authorizer.parse = (mode, report)
    defer { authorizer.parse = nil }
    let prepared: Result<OpaquePointer, SQLiteError> = text.withUnsafeBufferPointer { buffer in
      var statement: OpaquePointer?
      var tail: UnsafePointer<CChar>?
      let code = sqlite3_prepare_v3(
        handle, buffer.baseAddress, Int32(buffer.count), 0, &statement, &tail)
      // taken before what follows the statement is parsed: the report is the first statement's
      if let parse = authorizer.parse { report = parse.report }
      guard code == SQLITE_OK else {
        switch report.refusal {
        case .transactionControl: return .failure(.transactionControl(sql: sql))
        case .connectionSetting: return .failure(.connectionSetting(sql: sql))
        case nil: return .failure(failure(code, for: sql))
        }
      }
      guard let statement else { return .failure(.noStatement(sql: sql)) }
      if let tail, tail.pointee != 0 {
        var next: OpaquePointer?
        authorizer.parse?.mode = .tail
        let tailCode = sqlite3_prepare_v3(handle, tail, -1, 0, &next, nil)
        if tailCode != SQLITE_OK || next != nil {
          sqlite3_finalize(next)
          sqlite3_finalize(statement)
          return .failure(.severalStatements(sql: sql))
        }
      }
      return .success(statement)
    }
    return (prepared, report)
  }

  private func columnNames(of statement: OpaquePointer) -> [String] {
    (0..<sqlite3_column_count(statement)).map {
      String(cString: sqlite3_column_name(statement, $0))
    }
  }

  /// Throws everything a call refuses before SQLite runs its statement, but what its values alone show (a NaN, a Date
  /// outside its years).
  func check(_ sql: String, pieces: [String]) throws(SQLiteError) {
    // never a kept statement: SQLite parses one of those again only when it is stepped, so a column renamed since
    // would pass
    sqlite3_finalize(try makeStatement(sql, pieces: pieces).statement)
  }

  private func checkParameters(of statement: OpaquePointer, sql: String, valueCount: Int)
    throws(SQLiteError)
  {
    switch SQL.parameterFault(names: parameterNames(of: statement), valueCount: valueCount) {
    case nil: break
    case .valueNotAParameter(let valueNumber):
      throw .valueNotAParameter(sql: sql, valueNumber: valueNumber)
    case .handParameter: throw .handParameter(sql: sql)
    }
  }

  private func parameterNames(of statement: OpaquePointer) -> [String?] {
    (0..<sqlite3_bind_parameter_count(statement)).map {
      sqlite3_bind_parameter_name(statement, $0 + 1).map { String(cString: $0) }
    }
  }

  private func bind(
    _ binds: [(any SQLiteConvertible)?], to statement: OpaquePointer, sql: String
  )
    throws(SQLiteError)
  {
    try checkParameters(of: statement, sql: sql, valueCount: binds.count)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (i, bind) in binds.enumerated() {
      let n = Int32(i + 1)
      let code: Int32
      let value: SQLiteValue
      do throws(SQLiteError) {
        value = try bind?.sqliteValue ?? .null
      } catch .dateOutOfRange(let date, _, _) {
        // the Date knows neither its statement nor its place in it
        throw .dateOutOfRange(date, sql: sql, valueNumber: i + 1)
      }
      switch value {
      case .integer(let value): code = sqlite3_bind_int64(statement, n, value)
      case .real(let value):
        guard !value.isNaN else { throw .notANumber(sql: sql, valueNumber: i + 1) }
        code = sqlite3_bind_double(statement, n, value)
      case .text(let value):
        var text = value
        code = text.withUTF8 { utf8 in
          // a nil pointer would bind NULL: the empty string is bound from a static empty one
          guard let base = utf8.baseAddress, !utf8.isEmpty else {
            return sqlite3_bind_text64(statement, n, "", 0, transient, UInt8(SQLITE_UTF8))
          }
          return base.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
            sqlite3_bind_text64(statement, n, $0, UInt64(utf8.count), transient, UInt8(SQLITE_UTF8))
          }
        }
      case .blob(let value):
        code = value.withUnsafeBytes { bytes in
          guard let base = bytes.baseAddress, !bytes.isEmpty else {
            return sqlite3_bind_zeroblob(statement, n, 0)
          }
          return sqlite3_bind_blob64(statement, n, base, UInt64(bytes.count), transient)
        }
      case .null: code = sqlite3_bind_null(statement, n)
      }
      guard code == SQLITE_OK else { throw failure(code, for: sql) }
    }
  }

  private func value(in statement: OpaquePointer, column: Int32) -> SQLiteValue? {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
    case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
    case SQLITE_TEXT:
      guard let text = sqlite3_column_text(statement, column) else { return .text("") }
      let count = Int(sqlite3_column_bytes(statement, column))
      return String(validating: UnsafeBufferPointer(start: text, count: count), as: UTF8.self).map {
        .text($0)
      }
    case SQLITE_BLOB:
      let count = Int(sqlite3_column_bytes(statement, column))
      guard let blob = sqlite3_column_blob(statement, column), count > 0 else {
        return .blob(Data())
      }
      return .blob(Data(bytes: blob, count: count))
    default: return .null
    }
  }

  private func failure(_ code: Int32, for sql: String) -> SQLiteError {
    let extended = sqlite3_extended_errcode(handle)
    let failure = SQLiteFailure(
      code: extended & 0xff, extendedCode: extended,
      message: String(cString: sqlite3_errmsg(handle)), sql: sql, step: .statement)
    switch code & 0xff {
    case SQLITE_BUSY: return .busy(failure)
    case SQLITE_CONSTRAINT: return .constraint(failure)
    default: return .failed(failure)
    }
  }
}
