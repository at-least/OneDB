// One sqlite3 handle: opened, configured, and used by one thread at a time (its lane's, after the opener's). A
// statement stays prepared after its call, found again by its text, up to `Connection.keptLimit` of them, the one
// used longest ago dropped first: a statement run many times is parsed once, and what is kept cannot grow with the
// number of distinct texts a program runs.
import CSQLite
import Foundation

/// Whose statement SQLite is parsing, which decides what the statement may do.
enum ParseMode {
  /// A body's: no transaction control, no connection setting.
  case body
  /// The package's own (BEGIN, COMMIT, ROLLBACK, its PRAGMAs, VACUUM): everything.
  case own
  /// What follows a call's first statement: nothing of it may act, since the call is refused.
  case tail
}

/// Why a parse was refused.
enum ParseRefusal: Equatable {
  case transactionControl
  case connectionSetting
}

/// The authorizer's answer to one thing a statement being parsed would do.
enum Verdict: Equatable {
  case allow
  /// Allowed: the statement makes a table, an index, a trigger or a view.
  case allowMakingSchema
  /// Allowed: the statement gives `PRAGMA defer_foreign_keys` an argument.
  case allowSettingDeferral
  /// Denied; nil where the refusal has no kind of its own (what follows a call's first statement).
  case deny(ParseRefusal?)
}

/// What one parse of a statement saw: `prepare` empties it before the parse and returns it after.
struct ParseReport {
  var refusal: ParseRefusal?
  /// The statement makes a table, an index, a trigger or a view.
  var makesSchema = false
  /// The statement gave `PRAGMA defer_foreign_keys` an argument.
  var setsDeferral = false

  mutating func note(_ verdict: Verdict) {
    switch verdict {
    case .allow, .deny(nil): break
    case .allowMakingSchema: makesSchema = true
    case .allowSettingDeferral: setsDeferral = true
    // the error names transaction control before a connection setting, where a parse was denied both
    case .deny(let denied?): if refusal != .transactionControl { refusal = denied }
    }
  }
}

/// What SQLite's authorizer callback is given: the one way from the parser to the package. Lets transaction control
/// and connection settings through only while the package itself runs them; a body's BEGIN, COMMIT, ROLLBACK,
/// SAVEPOINT or RELEASE, its PRAGMA that sets, its ATTACH and DETACH, and its temporary tables, views, indexes and
/// triggers (which stay on the one connection, and stand before the file's own of the same name) are denied at
/// prepare, before anything runs (SQLite sets a flag PRAGMA while it parses, so a later refusal would come too late).
final class Authorizer {
  /// The parse `prepare` has under way: whose statement it is, and what the parse saw so far. Nil outside
  /// `prepare`, which alone writes and reads it.
  fileprivate var parse: (mode: ParseMode, report: ParseReport)?
  /// Whose statement is being stepped: the rules for a parse SQLite starts with no `prepare` of the package's. That
  /// is a statement prepared again at its step after the schema changed (a kept one of a body's, or the package's
  /// COMMIT), the statements VACUUM runs inside its step (an ATTACH among them), the PRAGMA behind a
  /// `pragma_table_info('t')` read, and the second parse of the check for a parameter written by hand. Such a parse
  /// is answered and nothing of it is noted: the text is one already parsed under the same rules, or holds nothing
  /// to note (a table-valued PRAGMA takes no argument that sets).
  fileprivate var stepping = ParseMode.body

  private static let temporarySchemaActions: Set<Int32> = [
    SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE, SQLITE_CREATE_TEMP_TRIGGER,
    SQLITE_CREATE_TEMP_VIEW, SQLITE_DROP_TEMP_INDEX, SQLITE_DROP_TEMP_TABLE,
    SQLITE_DROP_TEMP_TRIGGER, SQLITE_DROP_TEMP_VIEW,
  ]

  /// The PRAGMAs a body may give an argument: the two it sets, and those whose argument names what to read or do.
  private static let pragmasWithArgument: Set<String> = [
    "user_version", "defer_foreign_keys", "table_info", "table_xinfo", "table_list", "index_list",
    "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "integrity_check",
    "quick_check", "optimize", "incremental_vacuum",
  ]

  /// The answer to one call of SQLite's authorizer, from its values alone. Of a PRAGMA (the one action whose
  /// strings are read) `first` is its name as written, `second` its argument (nil with none) and `schema` the
  /// schema written before its name (nil with none).
  static func verdict(
    action: Int32, first: String?, second: String?, schema: String?, mode: ParseMode
  ) -> Verdict {
    if mode == .tail { return .deny(nil) }
    if action == SQLITE_CREATE_INDEX || action == SQLITE_CREATE_TABLE
      || action == SQLITE_CREATE_TRIGGER || action == SQLITE_CREATE_VIEW
      || action == SQLITE_CREATE_VTABLE
    {
      return .allowMakingSchema
    }
    // every column read comes through here: the few actions in question are told apart first
    let control = action == SQLITE_TRANSACTION || action == SQLITE_SAVEPOINT
    let setting =
      action == SQLITE_ATTACH || action == SQLITE_DETACH || temporarySchemaActions.contains(action)
    guard control || setting || action == SQLITE_PRAGMA, mode != .own else { return .allow }
    if control { return .deny(.transactionControl) }
    if !setting {
      guard second != nil, let first else { return .allow }
      let pragma = first.lowercased()
      // the temporary schema's version would stay on this connection alone
      if pragma == "user_version", schema == "temp" { return .deny(.connectionSetting) }
      if pragmasWithArgument.contains(pragma) {
        return pragma == "defer_foreign_keys" ? .allowSettingDeferral : .allow
      }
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
    // only a PRAGMA's strings are asked for, and every column read comes through here
    let isPragma = action == SQLITE_PRAGMA
    let verdict = Authorizer.verdict(
      action: action,
      first: isPragma ? name.map { String(cString: $0) } : nil,
      second: isPragma ? argument.map { String(cString: $0) } : nil,
      schema: isPragma ? schema.map { String(cString: $0) } : nil,
      mode: authorizer.parse?.mode ?? authorizer.stepping)
    authorizer.parse?.report.note(verdict)
    if case .deny = verdict { return SQLITE_DENY }
    return SQLITE_OK
  }

/// Confined to one thread at a time: the opener's until its lane's thread starts, then that thread's alone.
final class Connection: @unchecked Sendable {
  private let handle: OpaquePointer
  private let authorizer = Authorizer()

  /// How many of a body's statements stay prepared.
  static let keptLimit = 128
  /// A body's statements by their text, each with the count `used` stood at when it last ran.
  private var kept: [String: (statement: OpaquePointer, used: UInt64, makesSchema: Bool)] = [:]
  private var used: UInt64 = 0
  /// The package's own (BEGIN, COMMIT, ROLLBACK, its PRAGMAs): apart, since they were prepared with transaction
  /// control allowed, and a body's `COMMIT` must meet the authorizer, not one of these.
  private var ownKept: [String: OpaquePointer] = [:]
  var keptCount: Int { kept.count }
  func keeps(_ sql: String) -> Bool { kept[sql] != nil }

  /// The package's own refusal to open `path`, before or beside SQLite's: SQLITE_MISUSE, the words its fix.
  private static func refusedToOpen(_ path: String, saying words: String) -> SQLiteError {
    .cannotOpen(
      path: path,
      SQLiteFailure(code: SQLITE_MISUSE, extendedCode: SQLITE_MISUSE, message: words, sql: ""))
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
        path: path, SQLiteFailure(code: code & 0xff, extendedCode: code, message: message, sql: ""))
    }
    handle = opened
    let box = Unmanaged.passUnretained(authorizer).toOpaque()
    sqlite3_set_authorizer(handle, authorize, box)
    let timeout = busyTimeout.components
    sqlite3_busy_timeout(
      handle, Int32(clamping: timeout.seconds * 1000 + timeout.attoseconds / 1_000_000_000_000_000))
    do throws(SQLiteError) {
      if writer {
        let mode = try pragma("PRAGMA journal_mode = WAL")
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
      if !writer { try control("PRAGMA query_only = ON") }
    } catch {
      // with the statements it kept: a connection is not released while one of its statements lives
      close()
      // SQLite reads the file at its first statement: what that finds (no database, no permission) is the file's
      switch error {
      case .failed(let cause), .busy(let cause):
        throw .cannotOpen(
          path: path,
          SQLiteFailure(
            code: cause.code, extendedCode: cause.extendedCode, message: cause.message, sql: ""))
      default: break
      }
      throw error
    }
  }

  /// Drops a body's kept statements: each is parsed again at its next call.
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

  /// The prepared statement of a body's `sql`: the one kept, or a new one, kept in place of the one used longest ago;
  /// with it, whether it makes a table, an index, a trigger or a view. A parse that set deferral is noted in the
  /// write's `notes`.
  private func statement(for sql: String, pieces: [String], notes: WriteNotes?) throws(SQLiteError)
    -> (statement: OpaquePointer, makesSchema: Bool)
  {
    used += 1
    if let found = kept[sql] {
      kept[sql] = (found.statement, used, found.makesSchema)
      return (found.statement, found.makesSchema)
    }
    let parsed = prepare(sql, as: .body)
    // before any refusal: SQLite sets the PRAGMA while it parses, whatever becomes of the statement after
    if parsed.report.setsDeferral { notes?.setsDeferral = true }
    let made = try parsed.statement.get()
    if writesAParameterByHand(pieces, in: made) {
      sqlite3_finalize(made)
      throw .handParameter(sql: sql)
    }
    if kept.count >= Self.keptLimit, let oldest = kept.min(by: { $0.value.used < $1.value.used }) {
      sqlite3_finalize(oldest.value.statement)
      kept[oldest.key] = nil
    }
    kept[sql] = (made, used, parsed.report.makesSchema)
    return (made, parsed.report.makesSchema)
  }

  /// The statement holds a parameter that stands for an interpolated value without being it, which its parameters
  /// alone do not show: a `?` with a value's number (`?1`), which SQLite gives that value, or a value's own name
  /// written a second time. Asked once for a text, of the text as it was written between its values: prepared with
  /// each value under a number above all of theirs, a parameter with one of their numbers or names was written by
  /// hand. A quoted string or a comment that holds such a name is no parameter, and is left alone.
  private func writesAParameterByHand(_ pieces: [String], in made: OpaquePointer) -> Bool {
    let valueCount = pieces.count - 1
    guard valueCount > 0 else { return false }
    // SQLite numbers parameters up to 32766: past half of that the values cannot be moved above themselves, and
    // NULL stands in each one's place, so that any parameter left in the text was written by hand
    let movable = valueCount * 2 <= 32766
    var apart = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() {
      apart += (movable ? " ?\(valueCount + n + 1) " : " NULL ") + piece
    }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    // not through `prepare`: the text is `made`'s own but for its parameters, so its parse is answered as a body's
    // (`Authorizer.stepping`) and has nothing new to report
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

  /// Ends a statement's run and leaves it ready for its next: a statement not reset keeps its place among its rows,
  /// and holds its connection's read of the file open.
  private func rest(_ statement: OpaquePointer) {
    sqlite3_reset(statement)
    sqlite3_clear_bindings(statement)
  }

  var inTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

  /// Gives `steps` the package's own statement of `sql` to step, every parse SQLite starts meanwhile answered as the
  /// package's own (a statement prepared again after the schema changed, VACUUM's own statements), and leaves the
  /// statement ready for its next run.
  private func steppingOwn<T>(
    _ sql: String, _ steps: (OpaquePointer) throws(SQLiteError) -> T
  ) throws(SQLiteError) -> T {
    let statement = try ownStatement(for: sql)
    authorizer.stepping = .own
    defer { authorizer.stepping = .body }
    defer { rest(statement) }
    return try steps(statement)
  }

  /// Runs the package's own statement (BEGIN, COMMIT, ROLLBACK, a PRAGMA with no answer read).
  func control(_ sql: String) throws(SQLiteError) {
    try steppingOwn(sql) { statement throws(SQLiteError) in
      var code = sqlite3_step(statement)
      while code == SQLITE_ROW { code = sqlite3_step(statement) }
      guard code == SQLITE_DONE else { throw failure(code, for: sql) }
    }
  }

  /// A PRAGMA's one TEXT answer.
  func pragma(_ sql: String) throws(SQLiteError) -> String {
    try steppingOwn(sql) { statement throws(SQLiteError) in
      let code = sqlite3_step(statement)
      // SQLite's error is read only where SQLite failed: a PRAGMA that answers nothing is the package's mistake
      guard code == SQLITE_ROW || code == SQLITE_DONE else { throw failure(code, for: sql) }
      guard code == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
        preconditionFailure("\(sql) gave no answer")
      }
      return String(cString: text)
    }
  }

  /// Rolls back the open transaction, if SQLite has not already: what ends a body that threw, before its caller hears
  /// of it, so no connection goes back to its lane inside a transaction.
  func rollbackIfOpen() {
    guard inTransaction else { return }
    // a ROLLBACK's own failure still ends the transaction; one that did not would hand the next call an open one
    var refusal = ""
    do { try control("ROLLBACK") } catch { refusal = ": \(error)" }
    precondition(!inTransaction, "SQLite kept a transaction open after ROLLBACK\(refusal)")
  }

  /// Turns foreign key enforcement back on. A connection that stayed without it would take every later write's
  /// broken reference in silence, so that is no state to go on in.
  func enforceForeignKeys() {
    let state: String
    do {
      try control("PRAGMA foreign_keys = ON")
      state = try pragma("PRAGMA foreign_keys")
    } catch {
      preconditionFailure("foreign keys could not be turned back on: \(error)")
    }
    precondition(state == "1", "SQLite left foreign keys off")
  }

  /// Every row of the file that refers to a row that is not there (the first hundred).
  func foreignKeyViolations() throws(SQLiteError) -> [SQLiteForeignKeyViolation] {
    let sql = "SELECT \"table\", \"rowid\", \"parent\" FROM pragma_foreign_key_check LIMIT 100"
    do throws(SQLiteError) {
      return try rows(sql, binding: [], readOnly: false, atMostOne: false).map {
        row throws(SQLiteError) in
        SQLiteForeignKeyViolation(
          table: try row["table"], rowID: try row["rowid"], parent: try row["parent"])
      }
    } catch .failed(let cause) {
      // the check is the package's statement, not the caller's: named for what it is
      throw .failed(
        SQLiteFailure(
          code: cause.code, extendedCode: cause.extendedCode, message: cause.message,
          sql: "the check of every foreign key before the commit"))
    }
  }

  /// Runs one statement that returns no rows; the rows it changed itself. SQLite's count stays an earlier
  /// statement's after one that is no INSERT, UPDATE or DELETE: such a one leaves the total as it was, and counts 0.
  /// `notes` are those of the write the statement is part of.
  func execute(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String]? = nil,
    notes: WriteNotes? = nil
  ) throws(SQLiteError) -> Int {
    let before = sqlite3_total_changes64(handle)
    let (statement, makesSchema) = try statement(for: sql, pieces: pieces ?? [sql], notes: notes)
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
      if try !rows(temporary, binding: [], readOnly: false, atMostOne: false).isEmpty {
        if let notes, notes.madeTemporary == nil { notes.madeTemporary = sql }
        throw .connectionSetting(sql: sql)
      }
    }
    return sqlite3_total_changes64(handle) == before ? 0 : Int(sqlite3_changes64(handle))
  }

  /// Prepares, binds and runs one statement that returns rows; a second row is refused when `atMostOne`. `notes` are
  /// those of the write the statement is part of; a read has none.
  func rows(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String]? = nil,
    readOnly: Bool,
    atMostOne: Bool,
    notes: WriteNotes? = nil
  ) throws(SQLiteError) -> [SQLiteRow] {
    let statement = try statement(for: sql, pieces: pieces ?? [sql], notes: notes).statement
    defer { rest(statement) }
    if readOnly && sqlite3_stmt_readonly(statement) == 0 { throw .writeInRead(sql: sql) }
    guard sqlite3_column_count(statement) > 0 else {
      throw .wrongCall(sql: sql, returnsRows: false)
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
          names: (0..<sqlite3_column_count(statement)).map {
            String(cString: sqlite3_column_name(statement, $0))
          })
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

  /// The one statement of `sql`, parsed as `mode`'s, or why there is none (a second and none are refused), and what
  /// the parse saw, which holds whatever became of the statement. The one place the authorizer's report is written
  /// and read: emptied before the parse, taken out after it.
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
        // what follows the first statement: nothing but blanks, semicolons and comments may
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

  /// The names of the statement's parameters by their numbers, from 1: nil for one with no name (a `?`, or a number
  /// a `?N` left unused below it).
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
    switch SQL.parameterFault(names: parameterNames(of: statement), valueCount: binds.count) {
    case nil: break
    case .valueNotAParameter(let valueNumber):
      throw .valueNotAParameter(sql: sql, valueNumber: valueNumber)
    case .handParameter: throw .handParameter(sql: sql)
    }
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
        // SQLite would store NULL in a NaN's place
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

  /// A column's value; nil for TEXT whose bytes are no UTF-8, which a String cannot hold as they are.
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

  /// SQLite's answer `code` to `sql` as the error of its kind.
  private func failure(_ code: Int32, for sql: String) -> SQLiteError {
    let extended = sqlite3_extended_errcode(handle)
    let failure = SQLiteFailure(
      code: extended & 0xff, extendedCode: extended,
      message: String(cString: sqlite3_errmsg(handle)), sql: sql)
    switch code & 0xff {
    case SQLITE_BUSY: return .busy(failure)
    case SQLITE_CONSTRAINT: return .constraint(failure)
    default: return .failed(failure)
    }
  }
}
