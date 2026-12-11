// One sqlite3 handle: opened, configured, and used by one thread at a time (its lane's, after the opener's). A
// statement stays prepared after its call, found again by its text, up to `Connection.keptLimit` of them, the one
// used longest ago dropped first: a statement run many times is parsed once, and what is kept cannot grow with the
// number of distinct texts a program runs.
import CSwiftSQLite
import Foundation

/// Lets transaction control and connection settings through only while the package itself runs them; a body's
/// BEGIN, COMMIT, ROLLBACK, SAVEPOINT or RELEASE, its PRAGMA that sets, its ATTACH and DETACH, and its temporary
/// tables, views, indexes and triggers (which stay on the one connection, and stand before the file's own of the same
/// name) are denied at prepare, before anything runs (SQLite sets a flag PRAGMA while it parses, so a later refusal
/// would come too late).
final class Authorizer {
  var allowControl = false
  var deniedControl = false
  var deniedSetting = false
  /// While what follows a call's first statement is parsed: nothing of it may act, since the call is refused.
  var refuseAll = false
  /// The statement being parsed makes a table, an index, a trigger or a view.
  var makesSchema = false
  /// A statement parsed since this was last asked gave `PRAGMA defer_foreign_keys` an argument.
  var setDeferral = false
}

/// What makes or drops a temporary table, index, trigger or view.
private let temporarySchemaActions: Set<Int32> = [
  SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE, SQLITE_CREATE_TEMP_TRIGGER,
  SQLITE_CREATE_TEMP_VIEW, SQLITE_DROP_TEMP_INDEX, SQLITE_DROP_TEMP_TABLE,
  SQLITE_DROP_TEMP_TRIGGER, SQLITE_DROP_TEMP_VIEW,
]

/// The PRAGMAs a body may give an argument: the two it sets, and those whose argument names what to read or do.
private let pragmasWithArgument: Set<String> = [
  "user_version", "defer_foreign_keys", "table_info", "table_xinfo", "table_list", "index_list",
  "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "integrity_check",
  "quick_check", "optimize", "incremental_vacuum",
]

private let authorize:
  @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
  ) -> Int32 = { box, action, name, argument, schema, _ in
    guard let box else { return SQLITE_OK }
    let authorizer = Unmanaged<Authorizer>.fromOpaque(box).takeUnretainedValue()
    if authorizer.refuseAll { return SQLITE_DENY }
    if action == SQLITE_CREATE_INDEX || action == SQLITE_CREATE_TABLE
      || action == SQLITE_CREATE_TRIGGER || action == SQLITE_CREATE_VIEW
      || action == SQLITE_CREATE_VTABLE
    {
      authorizer.makesSchema = true
    }
    // every column read comes through here: the few actions in question are told apart first
    let control = action == SQLITE_TRANSACTION || action == SQLITE_SAVEPOINT
    let setting =
      action == SQLITE_ATTACH || action == SQLITE_DETACH || temporarySchemaActions.contains(action)
    guard control || setting || action == SQLITE_PRAGMA, !authorizer.allowControl else {
      return SQLITE_OK
    }
    if control {
      authorizer.deniedControl = true
      return SQLITE_DENY
    }
    if !setting {
      guard argument != nil, let name else { return SQLITE_OK }
      let pragma = String(cString: name).lowercased()
      // the temporary schema's version would stay on this connection alone
      if pragma == "user_version", let schema, strcmp(schema, "temp") == 0 {
        authorizer.deniedSetting = true
        return SQLITE_DENY
      }
      if pragma == "defer_foreign_keys" { authorizer.setDeferral = true }
      if pragmasWithArgument.contains(pragma) { return SQLITE_OK }
    }
    authorizer.deniedSetting = true
    return SQLITE_DENY
  }

/// Confined to one thread at a time: the opener's until its lane's thread starts, then that thread's alone.
final class Connection: @unchecked Sendable {
  let handle: OpaquePointer
  private let authorizer = Authorizer()

  /// How many of a body's statements stay prepared.
  static let keptLimit = 128
  /// A body's statements by their text, each with the count `used` stood at when it last ran.
  private var kept: [String: (statement: OpaquePointer, used: UInt64, makesSchema: Bool)] = [:]
  private var used: UInt64 = 0
  /// The package's own (BEGIN, COMMIT, ROLLBACK, its PRAGMAs): apart, since they were prepared with transaction
  /// control allowed, and a body's `COMMIT` must meet the authorizer, not one of these.
  /// The first statement of the write under way that wrote to the temporary schema.
  var madeTemporary: String?
  private var ownKept: [String: OpaquePointer] = [:]
  var keptCount: Int { kept.count }
  func keeps(_ sql: String) -> Bool { kept[sql] != nil }

  /// The package's own refusal to open `path`, before or beside SQLite's: SQLITE_MISUSE, the words its fix.
  private static func refusedToOpen(_ path: String, _ words: String) -> SQLiteError {
    .cannotOpen(
      path: path,
      SQLiteFailure(code: SQLITE_MISUSE, extendedCode: SQLITE_MISUSE, message: words, sql: ""))
  }

  init(path: String, writer: Bool, busyTimeout: Duration) throws(SQLiteError) {
    // `:memory:` and the empty path would give each connection a database of its own
    guard !path.isEmpty, path != ":memory:" else {
      throw Self.refusedToOpen(path, "the path names no file: give the path of a file on disk")
    }
    // C would end the path at a NUL, and open the file named by what stands before it
    guard !path.utf8.contains(0) else {
      throw Self.refusedToOpen(
        path, "the path holds a NUL character: give the path of a file on disk")
    }
    var opened: OpaquePointer?
    let flags =
      (writer ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READWRITE)
      | SQLITE_OPEN_NOMUTEX
      | SQLITE_OPEN_EXRESCODE
    let rc = sqlite3_open_v2(path, &opened, flags, nil)
    guard rc == SQLITE_OK, let opened else {
      let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
      sqlite3_close_v2(opened)
      throw .cannotOpen(
        path: path, SQLiteFailure(code: rc & 0xff, extendedCode: rc, message: message, sql: ""))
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
        guard mode == "wal" else {
          throw Self.refusedToOpen(
            path,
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
      case .failed(let f), .busy(let f):
        throw .cannotOpen(
          path: path,
          SQLiteFailure(code: f.code, extendedCode: f.extendedCode, message: f.message, sql: ""))
      default: break
      }
      throw error
    }
  }

  /// SQLite decides while it parses a statement whether a foreign key's RESTRICT acts at once or at the commit, by
  /// `PRAGMA defer_foreign_keys` as it stands then. Setting it makes SQLite parse every statement again; the end of
  /// the transaction, which sets it back, does not: a statement kept from a write that deferred would defer in every
  /// later one. So the statements kept are dropped when such a write ends.
  func endWrite() {
    if authorizer.setDeferral { forgetKept() }
    authorizer.setDeferral = false
    madeTemporary = nil
  }

  private func forgetKept() {
    for entry in kept.values { sqlite3_finalize(entry.statement) }
    kept = [:]
  }

  func close() {
    forgetKept()
    for statement in ownKept.values { sqlite3_finalize(statement) }
    ownKept = [:]
    sqlite3_close_v2(handle)
  }

  /// The prepared statement of a body's `sql`: the one kept, or a new one, kept in place of the one used longest ago.
  private func statement(for sql: String, pieces: [String]) throws(SQLiteError) -> OpaquePointer {
    used += 1
    if let found = kept[sql] {
      kept[sql] = (found.statement, used, found.makesSchema)
      return found.statement
    }
    authorizer.makesSchema = false
    let made = try prepare(sql)
    if writesAParameterByHand(pieces, in: made) {
      sqlite3_finalize(made)
      throw .handParameter(sql: sql)
    }
    if kept.count >= Self.keptLimit, let oldest = kept.min(by: { $0.value.used < $1.value.used }) {
      sqlite3_finalize(oldest.value.statement)
      kept[oldest.key] = nil
    }
    kept[sql] = (made, used, authorizer.makesSchema)
    return made
  }

  /// The statement holds a parameter that stands for an interpolated value without being it, which its parameters
  /// alone do not show: a `?` with a value's number (`?1`), which SQLite gives that value, or a value's own name
  /// written a second time. Asked once for a text, of the text as it was written between its values: prepared with
  /// each value under a number above all of theirs, a parameter with one of their numbers or names was written by
  /// hand. A quoted string or a comment that holds such a name is no parameter, and is left alone.
  private func writesAParameterByHand(_ pieces: [String], in made: OpaquePointer) -> Bool {
    let values = pieces.count - 1
    // SQLite numbers parameters up to 32766: past half of that the values cannot be moved above themselves
    guard values > 0, values * 2 <= 32766 else { return false }
    var apart = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() { apart += " ?\(values + n + 1) " + piece }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v3(handle, apart, -1, 0, &statement, nil) == SQLITE_OK else {
      // the statement stands only with a value's name in it: a value is part of a quoted name. With every value's
      // parameter there all the same, one of them was written by hand; with one missing, the bind names it
      return sqlite3_bind_parameter_count(made) == values
        && (1...values).allSatisfy { sqlite3_bind_parameter_index(made, SQL.parameter($0)) != 0 }
    }
    return (1...values).contains {
      sqlite3_bind_parameter_name(statement, Int32($0)) != nil
        || sqlite3_bind_parameter_index(statement, SQL.parameter($0)) != 0
    }
  }

  /// The package's own statement, kept.
  private func ownStatement(for sql: String) throws(SQLiteError) -> OpaquePointer {
    if let found = ownKept[sql] { return found }
    let made = try prepare(sql)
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

  /// Runs the package's own statement (BEGIN, COMMIT, ROLLBACK, a PRAGMA with no answer read).
  func control(_ sql: String) throws(SQLiteError) {
    authorizer.allowControl = true
    defer { authorizer.allowControl = false }
    let statement = try ownStatement(for: sql)
    defer { rest(statement) }
    var rc = sqlite3_step(statement)
    while rc == SQLITE_ROW { rc = sqlite3_step(statement) }
    guard rc == SQLITE_DONE else { throw failure(rc, sql) }
  }

  /// A PRAGMA's one TEXT answer.
  func pragma(_ sql: String) throws(SQLiteError) -> String {
    authorizer.allowControl = true
    defer { authorizer.allowControl = false }
    let statement = try ownStatement(for: sql)
    defer { rest(statement) }
    let rc = sqlite3_step(statement)
    guard rc == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
      throw failure(rc, sql)
    }
    return String(cString: text)
  }

  /// Rolls back the open transaction, if SQLite has not already: what ends a body that threw, before its caller hears
  /// of it, so no connection goes back to its lane inside a transaction.
  func rollbackIfOpen() {
    guard inTransaction else { return }
    // a ROLLBACK's own failure still ends the transaction; one that did not would hand the next call an open one
    try? control("ROLLBACK")
    precondition(!inTransaction, "SQLite kept a transaction open after ROLLBACK")
  }

  /// Turns foreign key enforcement back on. A connection that stayed without it would take every later write's
  /// broken reference in silence, so that is no state to go on in.
  func enforceForeignKeys() {
    try? control("PRAGMA foreign_keys = ON")
    precondition((try? pragma("PRAGMA foreign_keys")) == "1", "SQLite left foreign keys off")
  }

  /// Every row of the file that refers to a row that is not there (the first hundred).
  func foreignKeyViolations() throws(SQLiteError) -> [SQLiteForeignKeyViolation] {
    let sql = "SELECT \"table\", \"rowid\", \"parent\" FROM pragma_foreign_key_check LIMIT 100"
    do throws(SQLiteError) {
      return try rows(sql, [], readOnly: false, atMostOne: false).map { row throws(SQLiteError) in
        SQLiteForeignKeyViolation(
          table: try row["table"], rowID: try row["rowid"], parent: try row["parent"])
      }
    } catch .failed(let f) {
      // the check is the package's statement, not the caller's: named for what it is
      throw .failed(
        SQLiteFailure(
          code: f.code, extendedCode: f.extendedCode, message: f.message,
          sql: "the check of every foreign key before the commit"))
    }
  }

  /// Runs one statement that returns no rows; the rows it changed itself. SQLite's count stays an earlier
  /// statement's after one that is no INSERT, UPDATE or DELETE: such a one leaves the total as it was, and counts 0.
  func execute(_ sql: String, _ binds: [(any SQLiteConvertible)?], pieces: [String]? = nil)
    throws(SQLiteError) -> Int
  {
    let before = sqlite3_total_changes64(handle)
    let statement = try statement(for: sql, pieces: pieces ?? [sql])
    defer { rest(statement) }
    guard sqlite3_column_count(statement) == 0 else {
      throw .wrongCall(sql: sql, returnsRows: true)
    }
    try bind(statement, binds, sql)
    let rc = sqlite3_step(statement)
    guard rc == SQLITE_DONE else { throw failure(rc, sql) }
    // written `temp.name` with no TEMP, a table, a view or a trigger is made temporary and the authorizer is told
    // of an ordinary one: what the statement left in the temporary schema shows it
    if kept[sql]?.makesSchema == true {
      let temporary = "SELECT 1 AS \"made\" FROM sqlite_temp_schema LIMIT 1"
      if try !rows(temporary, [], readOnly: false, atMostOne: false).isEmpty {
        madeTemporary = madeTemporary ?? sql
        throw .connectionSetting(sql: sql)
      }
    }
    return sqlite3_total_changes64(handle) == before ? 0 : Int(sqlite3_changes64(handle))
  }

  /// Prepares, binds and runs one statement that returns rows; a second row is refused when `atMostOne`.
  func rows(
    _ sql: String, _ binds: [(any SQLiteConvertible)?], pieces: [String]? = nil, readOnly: Bool,
    atMostOne: Bool
  ) throws(SQLiteError) -> [SQLiteRow] {
    let statement = try statement(for: sql, pieces: pieces ?? [sql])
    defer { rest(statement) }
    if readOnly && sqlite3_stmt_readonly(statement) == 0 { throw .writeInRead(sql: sql) }
    guard sqlite3_column_count(statement) > 0 else {
      throw .wrongCall(sql: sql, returnsRows: false)
    }
    try bind(statement, binds, sql)
    var columns: Columns?
    var rows: [SQLiteRow] = []
    while true {
      let rc = sqlite3_step(statement)
      if rc == SQLITE_DONE { return rows }
      guard rc == SQLITE_ROW else { throw failure(rc, sql) }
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
        guard let value = value(statement, Int32(i)) else { throw .notUTF8(column: name, sql: sql) }
        values.append(value)
      }
      rows.append(SQLiteRow(columns: shared, values: values))
    }
  }

  /// The one statement of `sql`; refuses a second, and none.
  private func prepare(_ sql: String) throws(SQLiteError) -> OpaquePointer {
    let text = sql.utf8CString
    guard !text.dropLast().contains(0) else { throw .nulInSQL(sql: sql) }
    authorizer.deniedControl = false
    authorizer.deniedSetting = false
    let prepared: Result<OpaquePointer, SQLiteError> = text.withUnsafeBufferPointer { buffer in
      var statement: OpaquePointer?
      var tail: UnsafePointer<CChar>?
      let rc = sqlite3_prepare_v3(
        handle, buffer.baseAddress, Int32(buffer.count), 0, &statement, &tail)
      guard rc == SQLITE_OK else {
        if authorizer.deniedControl { return .failure(.transactionControl(sql: sql)) }
        if authorizer.deniedSetting { return .failure(.connectionSetting(sql: sql)) }
        return .failure(failure(rc, sql))
      }
      guard let statement else { return .failure(.noStatement(sql: sql)) }
      if let tail, tail.pointee != 0 {
        // what follows the first statement: nothing but blanks, semicolons and comments may
        var next: OpaquePointer?
        authorizer.refuseAll = true
        let tailRC = sqlite3_prepare_v3(handle, tail, -1, 0, &next, nil)
        authorizer.refuseAll = false
        if tailRC != SQLITE_OK || next != nil {
          sqlite3_finalize(next)
          sqlite3_finalize(statement)
          return .failure(.severalStatements(sql: sql))
        }
      }
      return .success(statement)
    }
    return try prepared.get()
  }

  /// The statement's parameters are the `values` interpolated, each under the name `SQL` wrote for it and none
  /// else. One of them SQLite does not see was written inside quotes or a comment; any other parameter was written by
  /// hand.
  private func checkParameters(_ statement: OpaquePointer, values: Int, _ sql: String)
    throws(SQLiteError)
  {
    let parameters = Int(sqlite3_bind_parameter_count(statement))
    var asWritten = parameters == values
    // SQLite numbers named parameters in the order they first stand, so each is looked at by its own number
    for n in 0..<(asWritten ? values : 0) {
      guard let name = sqlite3_bind_parameter_name(statement, Int32(n + 1)),
        strcmp(name, SQL.parameter(n + 1)) == 0
      else {
        asWritten = false
        break
      }
    }
    if asWritten { return }
    for n in 1...max(values, 1)
    where n <= values && sqlite3_bind_parameter_index(statement, SQL.parameter(n)) == 0 {
      throw .valueNotAParameter(sql: sql, valueNumber: n)
    }
    throw .handParameter(sql: sql)
  }

  private func bind(_ statement: OpaquePointer, _ binds: [(any SQLiteConvertible)?], _ sql: String)
    throws(SQLiteError)
  {
    try checkParameters(statement, values: binds.count, sql)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (i, bind) in binds.enumerated() {
      let n = Int32(i + 1)
      let rc: Int32
      let value: SQLiteValue
      do throws(SQLiteError) {
        value = try bind?.sqliteValue ?? .null
      } catch .dateOutOfRange(let date, _, _) {
        // the Date knows neither its statement nor its place in it
        throw .dateOutOfRange(date, sql: sql, valueNumber: i + 1)
      }
      switch value {
      case .integer(let value): rc = sqlite3_bind_int64(statement, n, value)
      case .real(let value):
        // SQLite would store NULL in a NaN's place
        guard !value.isNaN else { throw .notANumber(sql: sql, valueNumber: i + 1) }
        rc = sqlite3_bind_double(statement, n, value)
      case .text(let value):
        var text = value
        rc = text.withUTF8 { utf8 in
          // a nil pointer would bind NULL: the empty string is bound from a static empty one
          guard let base = utf8.baseAddress, !utf8.isEmpty else {
            return sqlite3_bind_text64(statement, n, "", 0, transient, UInt8(SQLITE_UTF8))
          }
          return base.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
            sqlite3_bind_text64(statement, n, $0, UInt64(utf8.count), transient, UInt8(SQLITE_UTF8))
          }
        }
      case .blob(let value):
        rc = value.withUnsafeBytes { bytes in
          guard let base = bytes.baseAddress, !bytes.isEmpty else {
            return sqlite3_bind_zeroblob(statement, n, 0)
          }
          return sqlite3_bind_blob64(statement, n, base, UInt64(bytes.count), transient)
        }
      case .null: rc = sqlite3_bind_null(statement, n)
      }
      guard rc == SQLITE_OK else { throw failure(rc, sql) }
    }
  }

  /// A column's value; nil for TEXT whose bytes are no UTF-8, which a String cannot hold as they are.
  private func value(_ statement: OpaquePointer, _ i: Int32) -> SQLiteValue? {
    switch sqlite3_column_type(statement, i) {
    case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, i))
    case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, i))
    case SQLITE_TEXT:
      guard let text = sqlite3_column_text(statement, i) else { return .text("") }
      let count = Int(sqlite3_column_bytes(statement, i))
      return String(validating: UnsafeBufferPointer(start: text, count: count), as: UTF8.self).map {
        .text($0)
      }
    case SQLITE_BLOB:
      let count = Int(sqlite3_column_bytes(statement, i))
      guard let blob = sqlite3_column_blob(statement, i), count > 0 else { return .blob(Data()) }
      return .blob(Data(bytes: blob, count: count))
    default: return .null
    }
  }

  /// SQLite's answer `rc` to `sql` as the error of its kind.
  func failure(_ rc: Int32, _ sql: String) -> SQLiteError {
    let extended = sqlite3_extended_errcode(handle)
    let failure = SQLiteFailure(
      code: extended & 0xff, extendedCode: extended,
      message: String(cString: sqlite3_errmsg(handle)), sql: sql)
    switch rc & 0xff {
    case SQLITE_BUSY: return .busy(failure)
    case SQLITE_CONSTRAINT: return .constraint(failure)
    default: return .failed(failure)
    }
  }
}
