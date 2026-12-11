// One sqlite3 handle: opened, configured, and used by one thread at a time (its lane's, after the opener's). Every
// statement is prepared for its call and finalized after it: muse writes id lists into its SQL, so a cache keyed by the
// text would grow with every distinct list (the trial measured 220 MB of it).
import CSwiftSQLite
import Foundation

/// Lets transaction control through only while the package itself runs it; a body's BEGIN, COMMIT, ROLLBACK, SAVEPOINT
/// or RELEASE is denied at prepare, before anything runs.
final class Authorizer {
  var allowControl = false
  var deniedControl = false
}

private let authorize:
  @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
  ) -> Int32 = { box, action, _, _, _, _ in
    guard action == SQLITE_TRANSACTION || action == SQLITE_SAVEPOINT, let box else {
      return SQLITE_OK
    }
    let authorizer = Unmanaged<Authorizer>.fromOpaque(box).takeUnretainedValue()
    if authorizer.allowControl { return SQLITE_OK }
    authorizer.deniedControl = true
    return SQLITE_DENY
  }

/// A rowid no row has: what `insert` sets as the last inserted before its statement, to know that it inserted one.
private let noRowID = Int64.min

/// Confined to one thread at a time: the opener's until its lane's thread starts, then that thread's alone.
final class Connection: @unchecked Sendable {
  let handle: OpaquePointer
  private let authorizer = Authorizer()

  init(path: String, writer: Bool, busyTimeout: Duration) throws(SQLiteError) {
    guard !path.isEmpty, path != ":memory:" else { throw .noFile(path: path) }
    var opened: OpaquePointer?
    let flags =
      (writer ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READWRITE)
      | SQLITE_OPEN_NOMUTEX
      | SQLITE_OPEN_EXRESCODE
    let rc = sqlite3_open_v2(path, &opened, flags, nil)
    guard rc == SQLITE_OK, let opened else {
      let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
      sqlite3_close_v2(opened)
      throw .failed(SQLiteFailure(code: rc & 0xff, extendedCode: rc, message: message, sql: ""))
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
        guard mode == "wal" else { throw .notWAL(path: path, journalMode: mode) }
      }
      if !writer { try control("PRAGMA query_only = ON") }
    } catch {
      sqlite3_close_v2(handle)
      throw error
    }
  }

  func close() { sqlite3_close_v2(handle) }

  var inTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

  var lastInsertedRowID: Int64 { sqlite3_last_insert_rowid(handle) }

  var changes: Int { Int(sqlite3_changes64(handle)) }

  /// Runs the package's own statement (BEGIN, COMMIT, ROLLBACK, a PRAGMA with no answer read).
  func control(_ sql: String) throws(SQLiteError) {
    authorizer.allowControl = true
    defer { authorizer.allowControl = false }
    let statement = try prepare(sql)
    defer { sqlite3_finalize(statement) }
    var rc = sqlite3_step(statement)
    while rc == SQLITE_ROW { rc = sqlite3_step(statement) }
    guard rc == SQLITE_DONE else { throw failure(rc, sql) }
  }

  /// A PRAGMA's one TEXT answer.
  func pragma(_ sql: String) throws(SQLiteError) -> String {
    let statement = try prepare(sql)
    defer { sqlite3_finalize(statement) }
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
    try? control("ROLLBACK")
  }

  /// Runs one statement that returns no rows; the rows it changed itself. SQLite's count stays an earlier
  /// statement's after one that is no INSERT, UPDATE or DELETE: such a one leaves the total as it was, and counts 0.
  func execute(_ sql: String, _ binds: [(any SQLiteConvertible)?]) throws(SQLiteError) -> Int {
    let before = sqlite3_total_changes64(handle)
    try runWithoutRows(sql, binds)
    return sqlite3_total_changes64(handle) == before ? 0 : Int(sqlite3_changes64(handle))
  }

  /// Runs one statement that returns no rows; the rowid it inserted, refused when it inserted none.
  func insert(_ sql: String, _ binds: [(any SQLiteConvertible)?]) throws(SQLiteError) -> Int64 {
    sqlite3_set_last_insert_rowid(handle, noRowID)
    try runWithoutRows(sql, binds)
    let id = sqlite3_last_insert_rowid(handle)
    guard id != noRowID else { throw .nothingInserted(sql: sql) }
    return id
  }

  private func runWithoutRows(_ sql: String, _ binds: [(any SQLiteConvertible)?])
    throws(SQLiteError)
  {
    let statement = try prepare(sql)
    defer { sqlite3_finalize(statement) }
    guard sqlite3_column_count(statement) == 0 else {
      throw .wrongCall(sql: sql, returnsRows: true)
    }
    try bind(statement, binds, sql)
    let rc = sqlite3_step(statement)
    guard rc == SQLITE_DONE else { throw failure(rc, sql) }
  }

  /// Prepares one statement and checks it as its call would, running nothing.
  func prepareOnly(_ sql: String, returnsRows: Bool, interpolatedValues: Int) throws(SQLiteError) {
    let statement = try prepare(sql)
    defer { sqlite3_finalize(statement) }
    let parameters = Int(sqlite3_bind_parameter_count(statement))
    guard parameters == 0 else {
      throw .bindCount(
        sql: sql, parameters: parameters + interpolatedValues, binds: interpolatedValues)
    }
    guard (sqlite3_column_count(statement) > 0) == returnsRows else {
      throw .wrongCall(sql: sql, returnsRows: !returnsRows)
    }
  }

  /// Prepares, binds and runs one statement that returns rows; a second row is refused when `atMostOne`.
  func rows(
    _ sql: String, _ binds: [(any SQLiteConvertible)?], readOnly: Bool, atMostOne: Bool
  ) throws(SQLiteError) -> [SQLiteRow] {
    let statement = try prepare(sql)
    defer { sqlite3_finalize(statement) }
    let count = sqlite3_column_count(statement)
    guard count > 0 else { throw .wrongCall(sql: sql, returnsRows: false) }
    if readOnly && sqlite3_stmt_readonly(statement) == 0 { throw .writeInRead(sql: sql) }
    try bind(statement, binds, sql)
    let columns = Columns(
      sql: sql, names: (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) })
    var rows: [SQLiteRow] = []
    while true {
      let rc = sqlite3_step(statement)
      if rc == SQLITE_DONE { return rows }
      guard rc == SQLITE_ROW else { throw failure(rc, sql) }
      if atMostOne && !rows.isEmpty { throw .severalRows(sql: sql) }
      rows.append(SQLiteRow(columns: columns, values: (0..<count).map { value(statement, $0) }))
    }
  }

  /// The one statement of `sql`; refuses a second, and none.
  private func prepare(_ sql: String) throws(SQLiteError) -> OpaquePointer {
    let bytes = Array(sql.utf8)
    let buffer = UnsafeMutableBufferPointer<CChar>.allocate(capacity: bytes.count + 1)
    defer { buffer.deallocate() }
    for (i, byte) in bytes.enumerated() { buffer[i] = CChar(bitPattern: byte) }
    buffer[bytes.count] = 0
    guard let base = buffer.baseAddress else { throw failure(SQLITE_NOMEM, sql) }
    var statement: OpaquePointer?
    var tail: UnsafePointer<CChar>?
    authorizer.deniedControl = false
    let rc = sqlite3_prepare_v3(handle, base, Int32(bytes.count + 1), 0, &statement, &tail)
    guard rc == SQLITE_OK else {
      if authorizer.deniedControl { throw .transactionControl(sql: sql) }
      throw failure(rc, sql)
    }
    guard let statement else { throw .noStatement(sql: sql) }
    if let tail, tail.pointee != 0 {
      // what follows the first statement: nothing but blanks, semicolons and comments may
      var next: OpaquePointer?
      let tailRC = sqlite3_prepare_v3(handle, tail, -1, 0, &next, nil)
      if tailRC != SQLITE_OK || next != nil {
        sqlite3_finalize(next)
        sqlite3_finalize(statement)
        throw .severalStatements(sql: sql)
      }
    }
    return statement
  }

  private func bind(_ statement: OpaquePointer, _ binds: [(any SQLiteConvertible)?], _ sql: String)
    throws(SQLiteError)
  {
    let parameters = Int(sqlite3_bind_parameter_count(statement))
    guard parameters == binds.count else {
      throw .bindCount(sql: sql, parameters: parameters, binds: binds.count)
    }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (i, bind) in binds.enumerated() {
      let n = Int32(i + 1)
      let rc: Int32
      switch try bind?.sqliteValue ?? .null {
      case .integer(let value): rc = sqlite3_bind_int64(statement, n, value)
      case .real(let value): rc = sqlite3_bind_double(statement, n, value)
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

  private func value(_ statement: OpaquePointer, _ i: Int32) -> SQLiteValue {
    switch sqlite3_column_type(statement, i) {
    case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, i))
    case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, i))
    case SQLITE_TEXT:
      guard let text = sqlite3_column_text(statement, i) else { return .text("") }
      let count = Int(sqlite3_column_bytes(statement, i))
      return .text(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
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
    case SQLITE_BUSY, SQLITE_LOCKED: return .busy(failure)
    case SQLITE_CONSTRAINT: return .constraint(failure)
    default: return .failed(failure)
    }
  }
}
