import CSQLite
import Foundation
import Synchronization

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

/// A caller's statement as SQLite parsed it.
private struct Parsed {
  let statement: Statement
  let makesSchema: Bool
  let altersTable: Bool
  let firstWrite: (action: Int32, table: String)?
  /// The bytes of the text up to the end of its statement, its `;` included.
  let length: Int

  /// SQLite gives an ALTER TABLE that checks the rows already there (ADD COLUMN … NOT NULL) a column, the check's own,
  /// and never a row.
  var returnsRows: Bool { !altersTable && statement.columnCount > 0 }
}

private struct ParseReport {
  var refusal: ParseRefusal?
  var makesSchema = false
  var altersTable = false
  /// The first INSERT, UPDATE or DELETE authorized, with its table: the statement's own, which SQLite authorizes before
  /// a trigger's.
  var firstWrite: (action: Int32, table: String)?

  mutating func note(_ verdict: Verdict) {
    switch verdict {
    case .allow, .deny(nil): break
    case .allowMakingSchema: makesSchema = true
    case .deny(let denied?):
      assert(refusal == nil || refusal == denied, "two kinds of refusal in one parse")
      refusal = denied
    }
  }
}

final class Authorizer {
  /// `.body` between parses, for those SQLite starts inside a caller's step (a statement prepared again after a
  /// schema change, the PRAGMA behind `pragma_table_info`); `steppingOwn` sets `.own` inside the package's own.
  fileprivate var mode = ParseMode.body
  fileprivate var report = ParseReport()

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
    guard let box = unsafe box else { return SQLITE_DENY }
    // the connection holds its authorizer, and SQLite calls this only inside the connection's own calls
    let authorizer = unsafe Unmanaged<Authorizer>.fromOpaque(box).takeUnretainedValue()
    // only a PRAGMA's strings are converted: every column read calls this
    let isPragma = action == SQLITE_PRAGMA
    let verdict = Authorizer.verdict(
      action: action,
      pragmaName: unsafe isPragma ? name.map { unsafe String(cString: $0) } : nil,
      pragmaArgument: unsafe isPragma ? argument.map { unsafe String(cString: $0) } : nil,
      schema: unsafe isPragma ? schema.map { unsafe String(cString: $0) } : nil,
      mode: authorizer.mode)
    authorizer.report.note(verdict)
    if action == SQLITE_ALTER_TABLE { authorizer.report.altersTable = true }
    let writes = action == SQLITE_INSERT || action == SQLITE_UPDATE || action == SQLITE_DELETE
    if writes, authorizer.report.firstWrite == nil {
      authorizer.report.firstWrite = unsafe (action, name.map { unsafe String(cString: $0) } ?? "")
    }
    if case .deny = verdict { return SQLITE_DENY }
    return SQLITE_OK
  }

/// The wait for another connection's lock, each pause timed by a clock. SQLite's own busy timeout adds up the pauses it
/// asked for, and where the system stretches a process's timers (a launchd job, an app in the background) each pause
/// lasts two or three times its length: a wait of 10 seconds lasted more than 20, while its error said 10. Only the
/// pauses count, as in SQLite's own: not the work between two locks one call waits for, nor a time the device slept.
final class BusyWait {
  let timeout: Duration
  private var paused = Duration.zero

  init(timeout: Duration) { self.timeout = timeout }

  /// SQLite's own pauses, in milliseconds, the last one again until the end: short at first, as most locks end soon.
  static let pauseMilliseconds: [Int64] = [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100]

  /// The pause before the try after `tries` failed ones, having paused `paused` since the first; nil once that is the
  /// timeout. SQLite gives no negative `tries`: it calls no handler after one gave up.
  static func nextPause(afterTries tries: Int32, paused: Duration, timeout: Duration) -> Duration? {
    let left = timeout - paused
    guard left > .zero else { return nil }
    let step = pauseMilliseconds[min(Int(tries), pauseMilliseconds.count - 1)]
    return min(.milliseconds(step), left)
  }

  /// Pauses through `pausing` before the next try and says whether there is one. What counts is how long `pausing` took
  /// on the suspending clock, which stops while the device sleeps, as the connection that holds the lock does. SQLite
  /// counts the tries from 0 at each call that waits, where the time paused starts from nothing again; a call that
  /// waits for a second lock goes on counting.
  func pausesBeforeNextTry(afterTries tries: Int32, pausing: (Duration) -> Void) -> Bool {
    if tries == 0 { paused = .zero }
    guard let pause = Self.nextPause(afterTries: tries, paused: paused, timeout: timeout) else {
      return false
    }
    let clock = SuspendingClock()
    let began = clock.now
    pausing(pause)
    paused += clock.now - began
    return true
  }
}

private let waitForTheLock: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32 = {
  box, tries in
  guard let box = unsafe box else { return 0 }
  // the connection holds its BusyWait, and SQLite calls this only inside the connection's own calls
  let wait = unsafe Unmanaged<BusyWait>.fromOpaque(box).takeUnretainedValue()
  let tryAgain = wait.pausesBeforeNextTry(afterTries: tries) { pause in
    let parts = pause.components
    // rounded up: a part of a millisecond left would pause none and try again at once
    let milliseconds =
      parts.seconds * 1000 + (parts.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
    _ = sqlite3_sleep(Int32(clamping: milliseconds))
  }
  return tryAgain ? 1 : 0
}

/// The one call SQLite takes from another thread than the connection's. `@safe`: `ReadLimit` holds one only from `begin`
/// to `finish`, which `Connection.limited` alone calls, the connection open, and calls it under its lock.
@safe private struct Interrupter: Sendable {
  private nonisolated(unsafe) let handle: OpaquePointer
  fileprivate init(_ handle: OpaquePointer) { unsafe self.handle = unsafe handle }
  func interrupt() { unsafe sqlite3_interrupt(handle) }
}

final class ReadLimit: Sendable {
  let duration: Duration
  private let end: ContinuousClock.Instant
  private let running = Mutex<Interrupter?>(nil)

  init(_ duration: Duration) {
    self.duration = duration
    // a century at most: Task.sleep crashes on an instant its nanoseconds cannot hold
    end = .now + min(max(duration, .zero), .seconds(100 * 365 * 86_400))
  }

  var hasPassed: Bool { ContinuousClock.now >= end }
  var neverStartedError: SQLiteError { .timedOut(sql: nil, limit: duration) }

  func waitUntilPassed() async throws { try await Task.sleep(until: end, clock: .continuous) }

  fileprivate func begin(on connection: Connection) {
    running.withLock { $0 = connection.interrupter }
  }
  /// Once it returns, no `interrupt` reaches the connection.
  fileprivate func finish() { running.withLock { $0 = nil } }
  func interrupt() { running.withLock { $0?.interrupt() } }

  /// Again and again: SQLite forgets an interrupt that came just before a statement started.
  func interruptUntilCancelled() async throws {
    while true {
      interrupt()
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}

/// Used by one thread at a time, the opener's until its lane's thread takes it, but for its `interrupter`.
/// `@safe`: `handle` is open from `init` to `close()`, the last call; a kept statement is dropped from its dictionary
/// where it is finalized; a text SQLite lends (an error's, a column's) is copied before the next call.
@safe final class Connection {
  private let handle: OpaquePointer
  private let authorizer = Authorizer()
  private let busyWait: BusyWait

  static let keptLimit = 128
  private var kept: [String: (parsed: Parsed, lastUse: UInt64)] = [:]
  private var useCount: UInt64 = 0
  /// Apart from `kept`: prepared with transaction control allowed, which a body's `COMMIT` must never find.
  private var ownKept: [String: Statement] = [:]
  var keptCount: Int { kept.count }
  func keeps(_ sql: String) -> Bool { kept[sql] != nil }

  private var limit: ReadLimit?
  private var timedOutError: SQLiteError?

  private static func refusedToOpen(
    _ path: String, code: Int32 = SQLITE_MISUSE, saying words: String
  ) -> SQLiteError {
    .cannotOpen(
      path: path,
      SQLiteFailure(code: code, extendedCode: code, message: words, sql: "", step: .openCheck))
  }

  convenience init(writing path: String, file: SQLiteFile, busyTimeout: Duration)
    throws(SQLiteError)
  {
    try Self.refuseNonFilePath(path)
    // never removed where the open then fails: another process may have opened it and written by then
    if file == .mustBeNew { try Self.makeFile(at: path) }
    try self.init(path: path, writer: true, file: file, busyTimeout: busyTimeout)
  }

  convenience init(reading path: String, busyTimeout: Duration) throws(SQLiteError) {
    try Self.refuseNonFilePath(path)
    try self.init(path: path, writer: false, file: .mustExist, busyTimeout: busyTimeout)
  }

  private static func refuseNonFilePath(_ path: String) throws(SQLiteError) {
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
  }

  /// Made here and opened after: sqlite3_open_v2 takes no flag that refuses a file already there. With the
  /// permissions SQLite gives a file it makes.
  private static func makeFile(at path: String) throws(SQLiteError) {
    let made = unsafe open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o644)
    let reason = errno
    guard made >= 0 else {
      if reason == EEXIST { throw .fileExists(path: path) }
      throw .cannotOpen(
        path: path,
        SQLiteFailure(
          code: SQLITE_CANTOPEN, extendedCode: SQLITE_CANTOPEN,
          message: unsafe String(cString: strerror(reason)), sql: "", step: .open))
    }
    _ = Foundation.close(made)
  }

  /// SQLite takes an empty file for a database with nothing in it, and writes over a file too short to be one.
  private func refuseNonDatabase(at path: String, file: SQLiteFile) throws(SQLiteError) {
    // before the pages are counted: another process making the database now has written none or its first whole
    var found = stat()
    let isEmpty = unsafe stat(path, &found) != 0 || found.st_size == 0
    guard try pragma("PRAGMA page_count", during: .open) == "0" else { return }
    if isEmpty && file != .mustExist { return }
    throw Self.refusedToOpen(
      path, code: SQLITE_NOTADB,
      saying: isEmpty
        ? "the file is empty, so no database, and .mustExist makes none: give the path the database is at, or open it as .madeIfMissing to make one there"
        : "file is not a database: give the path the database is at, or open a path where nothing is as .madeIfMissing to make one there"
    )
  }

  private init(path: String, writer: Bool, file: SQLiteFile, busyTimeout: Duration)
    throws(SQLiteError)
  {
    busyWait = BusyWait(timeout: busyTimeout)
    var opened: OpaquePointer?
    let flags =
      SQLITE_OPEN_READWRITE | (file == .madeIfMissing ? SQLITE_OPEN_CREATE : 0)
      | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
    let code = unsafe sqlite3_open_v2(path, &opened, flags, nil)
    guard code == SQLITE_OK, let opened = unsafe opened else {
      let message =
        unsafe opened.map { unsafe String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
      let isMissing =
        unsafe file != .madeIfMissing && opened.map { unsafe sqlite3_system_errno($0) } == ENOENT
      unsafe sqlite3_close_v2(opened)
      if isMissing { throw .noFile(path: path) }
      throw .cannotOpen(
        path: path,
        SQLiteFailure(code: code & 0xff, extendedCode: code, message: message, sql: "", step: .open)
      )
    }
    unsafe handle = unsafe opened
    let box = unsafe Unmanaged.passUnretained(authorizer).toOpaque()
    unsafe sqlite3_set_authorizer(handle, authorize, box)
    // PRAGMA busy_timeout reads 0 with a handler of the connection's own
    unsafe sqlite3_busy_handler(
      handle, waitForTheLock, unsafe Unmanaged.passUnretained(busyWait).toOpaque())
    do throws(SQLiteError) {
      if writer {
        try refuseNonDatabase(at: path, file: file)
        let mode = try pragma("PRAGMA journal_mode = WAL", during: .open)
        // SQLite opens a file it may not write for reading alone, and says so only at the first write
        guard unsafe sqlite3_db_readonly(handle, "main") == 0 else {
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
      close()
      // SQLite reads the file at its first statement: what that finds (no database, no permission) is the file's
      switch error {
      case .failed(let cause), .busy(let cause): throw .cannotOpen(path: path, cause)
      default: break
      }
      throw error
    }
  }

  func close() {
    for entry in kept.values { unsafe entry.parsed.statement.finalize() }
    kept = [:]
    for statement in ownKept.values { unsafe statement.finalize() }
    ownKept = [:]
    unsafe sqlite3_close_v2(handle)
  }

  /// What stops a read past its limit: sqlite3_interrupt, not a progress handler, which SQLite never asks during the one
  /// step of a `SELECT count(*)`.
  fileprivate var interrupter: Interrupter { unsafe Interrupter(handle) }

  /// `body` holds none of the package's own statements: a ROLLBACK stopped halfway would leave its transaction open.
  func limited<T>(to limit: ReadLimit, _ body: () throws -> T) throws -> T {
    self.limit = limit
    limit.begin(on: self)
    defer {
      limit.finish()
      self.limit = nil
      timedOutError = nil
    }
    let value = try body()
    if let timedOutError { throw timedOutError }
    return value
  }

  /// SQLite forgets an interrupt between two statements: a body of many short ones is stopped here.
  func refusePastLimit(_ sql: String) throws(SQLiteError) {
    if let timedOutError { throw timedOutError }
    if let limit, limit.hasPassed { throw stop(limit, at: sql) }
  }

  private func stop(_ limit: ReadLimit, at sql: String) -> SQLiteError {
    let error = SQLiteError.timedOut(sql: sql, limit: limit.duration)
    timedOutError = error
    return error
  }

  private func keptStatement(for sql: String, pieces: [String]) throws(SQLiteError) -> Parsed {
    useCount += 1
    if let found = kept[sql] {
      kept[sql] = (found.parsed, useCount)
      return found.parsed
    }
    let parsed = try makeStatement(sql, pieces: pieces)
    if kept.count >= Self.keptLimit,
      let oldest = kept.min(by: { $0.value.lastUse < $1.value.lastUse })
    {
      unsafe oldest.value.parsed.statement.finalize()
      kept[oldest.key] = nil
    }
    kept[sql] = (parsed, useCount)
    return parsed
  }

  /// The caller finalizes the statement.
  private func makeStatement(_ sql: String, pieces: [String]) throws(SQLiteError) -> Parsed {
    let parsed = try prepare(sql, as: .body)
    let made = parsed.statement
    do throws(SQLiteError) {
      if try writesAValuesParameterByHand(pieces, in: made, sql: sql) {
        throw .handParameter(sql: sql)
      }
      try checkParameters(of: made, sql: sql, valueCount: pieces.count - 1)
      // after the parameters: a value inside quotes or a comment is told that
      if let valueNumber = SQL.orderingValueNumber(in: pieces) {
        throw .valueOrdersNothing(sql: sql, valueNumber: valueNumber)
      }
    } catch {
      unsafe made.finalize()
      throw error
    }
    return parsed
  }

  /// By the pieces, not the text: a value and a parameter written by hand in its place make one text. With the
  /// schema's version, as what the table is decides what is refused.
  private var insertions: [[String]: (made: [String], schemaVersion: String)] = [:]

  /// The pieces `insert` runs for a statement it was given: a RETURNING of the rowid where the statement ends, its `;`
  /// left out. That it is an INSERT and where it ends SQLite says, so a comment or a WITH before it changes nothing.
  func insertion(of sql: String, pieces: [String]) throws(SQLiteError) -> [String] {
    let schemaVersion = try answerOfOwn("PRAGMA schema_version", inCallOf: sql)[0]
    if let found = insertions[pieces], found.schemaVersion == schemaVersion { return found.made }
    let parsed = try makeStatement(sql, pieces: pieces)
    defer { unsafe parsed.statement.finalize() }
    guard let write = parsed.firstWrite, write.action == SQLITE_INSERT,
      !parsed.returnsRows
    else { throw .notAnInsert(sql: sql) }
    let rowid = try rowidName(of: write.table, sql: sql)
    let utf8 = Array(sql.utf8)
    let end =
      parsed.length > 0 && utf8[parsed.length - 1] == UInt8(ascii: ";")
      ? parsed.length - 1 : parsed.length
    // what follows a value is the last piece's, and a `;` follows every value of the one statement
    let last = Array(pieces[pieces.count - 1].utf8)
    let lastPieceEnd = end - (utf8.count - last.count)
    precondition(lastPieceEnd >= 0, "the statement of \(sql) ends before its last value")
    var made = pieces
    made[made.count - 1] =
      String(decoding: last.prefix(lastPieceEnd), as: UTF8.self)
      + "\nRETURNING \(rowid) AS \"rowid\""
    // the caller's statement prepared, so a refusal of this one is the RETURNING's: kept for the call
    do throws(SQLiteError) {
      _ = try keptStatement(for: SQL.text(of: made), pieces: made)
    } catch .failed(let failure) where failure.code == SQLITE_ERROR {
      // a CREATE TABLE writes sqlite_schema first, and takes no RETURNING
      throw .notAnInsert(sql: sql)
    } catch {
      throw Self.naming(.statement, sql: sql, in: error)
    }
    if insertions.count >= Self.keptLimit { insertions = [:] }
    insertions[pieces] = (made, schemaVersion)
    return made
  }

  private static let rowidNames = ["rowid", "_rowid_", "oid"]

  /// The first of SQLite's names for the rowid that no column of `table` takes; refused where the rowid is none
  /// `insert` can give back: a view's, a virtual table's, a WITHOUT ROWID table's, or one every name hides.
  private func rowidName(of table: String, sql: String) throws(SQLiteError) -> String {
    let name = table.replacingOccurrences(of: "'", with: "''")
    let names = Self.rowidNames.map { "'\($0)'" }.joined(separator: ", ")
    // an aggregate, so a row comes for a table pragma_table_list does not list under main: sqlite_master, which a
    // CREATE TABLE writes first, and a table made in temp
    let answer = try answerOfOwn(
      """
      SELECT coalesce(max("type"), ''), coalesce(max("wr"), 0), coalesce((SELECT group_concat(lower("name"), ' ') \
      FROM pragma_table_xinfo('\(name)') WHERE lower("name") IN (\(names))), '') \
      FROM pragma_table_list WHERE "schema" = 'main' AND "name" = '\(name)'
      """, inCallOf: sql)
    if answer[0] == "view" { throw .insertWithoutRowid(sql: sql, table: .view) }
    if answer[0] == "virtual" { throw .insertWithoutRowid(sql: sql, table: .virtual) }
    if answer[1] == "1" { throw .insertWithoutRowid(sql: sql, table: .withoutRowid) }
    let taken = answer[2].split(separator: " ")
    guard let free = Self.rowidNames.first(where: { !taken.contains(Substring($0)) })
    else {
      throw .insertWithoutRowid(sql: sql, table: .rowidNamesTaken)
    }
    return free
  }

  /// A hand-written `?1`, or a value's own name written again, is that value's parameter: `made` hides both, so the
  /// text is parsed again with its values apart.
  private func writesAValuesParameterByHand(
    _ pieces: [String], in made: Statement, sql: String
  ) throws(SQLiteError) -> Bool {
    guard let apart = SQL.valuesApart(in: pieces) else { return false }
    // `made`'s own text but for its parameters: its verdicts were reported by the first parse
    let (code, statement) = apart.text.withCString { text in
      let (code, statement, _, _) = unsafe parse(text, as: .body)
      return (code, statement)
    }
    defer { unsafe statement?.finalize() }
    // not a text SQLite refused, which the check below would take it for
    if code & 0xff == SQLITE_INTERRUPT { throw failure(code, for: sql) }
    return SQL.writesAValuesParameterByHand(
      valueCount: pieces.count - 1, names: made.parameterNames,
      namesApart: code == SQLITE_OK ? statement?.parameterNames ?? [] : nil,
      apartAsParameters: apart.asParameters)
  }

  private func ownStatement(for sql: String) throws(SQLiteError) -> Statement {
    if let found = ownKept[sql] { return found }
    let made = try prepare(sql, as: .own).statement
    ownKept[sql] = made
    return made
  }

  var isInTransaction: Bool { unsafe sqlite3_get_autocommit(handle) == 0 }

  private func steppingOwn<T>(
    _ sql: String, _ steps: (Statement) throws(SQLiteError) -> T
  ) throws(SQLiteError) -> T {
    let statement = try ownStatement(for: sql)
    authorizer.mode = .own
    defer { authorizer.mode = .body }
    defer { statement.resetAndClearBindings() }
    return try steps(statement)
  }

  /// The error of a statement of the package's own as its caller is told it: by `step`, and by `sql`, the caller's
  /// statement, where the step is one.
  private static func naming(_ step: SQLiteStep, sql: String = "", in error: SQLiteError)
    -> SQLiteError
  {
    func own(_ cause: SQLiteFailure) -> SQLiteFailure {
      SQLiteFailure(
        code: cause.code, extendedCode: cause.extendedCode, message: cause.message, sql: sql,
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
      try runOwn(sql)
    } catch {
      throw Self.naming(step, in: error)
    }
  }

  func pragma(_ sql: String, during step: SQLiteStep) throws(SQLiteError) -> String {
    do throws(SQLiteError) {
      return try answerOfOwn(sql)[0]
    } catch {
      throw Self.naming(step, in: error)
    }
  }

  var pagesWritten: Int64 {
    var pages: Int64 = 0
    var highest: Int64 = 0
    let code = unsafe sqlite3_db_status64(handle, SQLITE_DBSTATUS_CACHE_WRITE, &pages, &highest, 0)
    precondition(code == SQLITE_OK, "SQLite has no count of the pages written (\(code))")
    return pages
  }

  func vacuum() throws(SQLiteError) -> Bool {
    do throws(SQLiteError) {
      try runOwn("VACUUM")
    } catch {
      throw Self.naming(.vacuum, in: error)
    }
    do throws(SQLiteError) {
      // PASSIVE: any other kind waits, with every write queued behind it, for a read under way
      let answer = try answerOfOwn("PRAGMA wal_checkpoint(PASSIVE)")
      return answer[0] == "0" && answer[1] == answer[2]
    } catch {
      throw Self.naming(.vacuumCheckpoint, in: error)
    }
  }

  /// Its failure holds `sql`, for a crash's words; one that reaches a caller loses it in `naming`.
  private func runOwn(_ sql: String) throws(SQLiteError) {
    try steppingOwn(sql) { statement throws(SQLiteError) in
      var code = statement.step()
      while code == SQLITE_ROW { code = statement.step() }
      guard code == SQLITE_DONE else { throw failure(code, for: sql) }
    }
  }

  /// The answer of `own`, a statement of the package's run inside the call of `sql`, a caller's: a failure names `sql`.
  func answerOfOwn(_ own: String, inCallOf sql: String) throws(SQLiteError) -> [String] {
    do throws(SQLiteError) {
      return try answerOfOwn(own)
    } catch {
      throw Self.naming(.statement, sql: sql, in: error)
    }
  }

  private func answerOfOwn(_ sql: String) throws(SQLiteError) -> [String] {
    try steppingOwn(sql) { statement throws(SQLiteError) in
      let code = statement.step()
      // a PRAGMA that answers nothing is the package's mistake, not SQLite's failure
      guard code == SQLITE_ROW || code == SQLITE_DONE else { throw failure(code, for: sql) }
      guard code == SQLITE_ROW else { preconditionFailure("\(sql) gave no answer") }
      return try (0..<statement.columnCount).map { column throws(SQLiteError) in
        precondition(!statement.isNull(at: column), "\(sql) answered NULL")
        guard let text = statement.text(at: column) else {
          throw failure(SQLITE_NOMEM, for: sql)
        }
        return text
      }
    }
  }

  func rollbackIfOpen() {
    guard isInTransaction else { return }
    // a ROLLBACK's own failure still ends the transaction; one that did not would hand the next call an open one
    var refusal = ""
    do { try runOwn("ROLLBACK") } catch { refusal = ": \(error)" }
    precondition(!isInTransaction, "SQLite kept a transaction open after ROLLBACK\(refusal)")
  }

  /// Crashes where SQLite does not turn enforcement back on: the connection would take every later broken reference
  /// in silence.
  func enforceForeignKeys() {
    let state: String
    do {
      try runOwn("PRAGMA foreign_keys = ON")
      state = try answerOfOwn("PRAGMA foreign_keys")[0]
    } catch {
      preconditionFailure("foreign keys could not be turned back on: \(error)")
    }
    precondition(state == "1", "SQLite left foreign keys off")
  }

  func foreignKeyViolations() throws(SQLiteError) -> [SQLiteForeignKeyViolation] {
    // ordered: SQLite checks the tables in the order its hash of their names gives; as bytes, so that a name that is
    // not UTF-8, which another program gave, is told with its broken characters replaced and not refused
    let sql =
      "SELECT CAST(\"table\" AS BLOB) AS \"table\", \"rowid\", CAST(\"parent\" AS BLOB) AS \"parent\" FROM pragma_foreign_key_check ORDER BY \"table\", \"rowid\" LIMIT \(SQLiteForeignKeyViolation.listLimit)"
    do throws(SQLiteError) {
      return try rows(
        sql, binding: [], pieces: [sql], readOnly: false, atMostOne: false,
        oneColumn: false
      ).map {
        row throws(SQLiteError) in
        SQLiteForeignKeyViolation(
          table: String(decoding: try row["table"] as Data, as: UTF8.self),
          rowID: try row["rowid"],
          parent: String(decoding: try row["parent"] as Data, as: UTF8.self))
      }
    } catch {
      throw Self.naming(.foreignKeyCheck, in: error)
    }
  }

  enum Executed: Equatable {
    case changed(Int)
    case madeTemporary
  }

  func execute(_ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String])
    throws(SQLiteError) -> Executed
  {
    let before = unsafe sqlite3_total_changes64(handle)
    let parsed = try keptStatement(for: sql, pieces: pieces)
    let statement = parsed.statement
    defer { statement.resetAndClearBindings() }
    guard !parsed.returnsRows else {
      throw .wrongCall(sql: sql, returnsRows: true)
    }
    try bind(binds, to: statement, sql: sql)
    let code = statement.step()
    guard code == SQLITE_DONE else { throw failure(code, for: sql) }
    // written `temp.name` with no TEMP, a table, a view or a trigger is made temporary and the authorizer is told
    // of an ordinary one: what the statement left in the temporary schema shows it
    if parsed.makesSchema {
      let found = try answerOfOwn("SELECT count(*) FROM sqlite_temp_schema", inCallOf: sql)
      if found[0] != "0" { return .madeTemporary }
    }
    // SQLite's count stays an earlier statement's after one that is no INSERT, UPDATE or DELETE: such a one leaves
    // the total as it was
    return unsafe .changed(
      sqlite3_total_changes64(handle) == before ? 0 : Int(sqlite3_changes64(handle)))
  }

  /// `named`: the statement its errors name, `insert`'s caller's where `sql` has the RETURNING it added.
  func rows(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String],
    named: String? = nil,
    readOnly: Bool,
    atMostOne: Bool,
    oneColumn: Bool
  ) throws(SQLiteError) -> [SQLiteRow] {
    let parsed: Parsed
    do throws(SQLiteError) {
      parsed = try keptStatement(for: sql, pieces: pieces)
    } catch {
      guard let named else { throw error }
      throw Self.naming(.statement, sql: named, in: error)
    }
    let statement = parsed.statement
    let sql = named ?? sql
    defer { statement.resetAndClearBindings() }
    // SQLite calls the EXPLAIN of a write a write, though it runs nothing of it
    if readOnly && statement.writes && !statement.isExplain {
      throw .writeInRead(sql: sql)
    }
    guard parsed.returnsRows else {
      throw .wrongCall(sql: sql, returnsRows: false)
    }
    if oneColumn && statement.columnCount != 1 {
      throw .notOneColumn(sql: sql, columns: statement.columnNames)
    }
    try bind(binds, to: statement, sql: sql)
    var columns: Columns?
    var rows: [SQLiteRow] = []
    while true {
      let code = statement.step()
      if code == SQLITE_DONE { return rows }
      guard code == SQLITE_ROW else { throw failure(code, for: sql) }
      if atMostOne && !rows.isEmpty { throw .severalRows(sql: sql) }
      // read once the statement has run: SQLite prepares a kept statement again when the schema changed since, and
      // a `SELECT *` then has the table's columns of now
      let shared =
        columns
        ?? Columns(
          sql: sql,
          names: statement.columnNames)
      columns = shared
      var values: [SQLiteValue] = []
      for (i, name) in shared.names.enumerated() {
        switch statement.value(at: Int32(i)) {
        case .value(let value): values.append(value)
        case .notUTF8: throw .notUTF8(column: name, sql: sql)
        case .outOfMemory: throw failure(SQLITE_NOMEM, for: sql)
        }
      }
      rows.append(SQLiteRow(columns: shared, values: values))
    }
  }

  private func prepare(_ sql: String, as mode: ParseMode) throws(SQLiteError) -> Parsed {
    guard !sql.utf8.contains(0) else { throw .nulInSQL(sql: sql) }
    let prepared: Result<Parsed, SQLiteError> =
      sql.withCString { text in
        let (code, made, end, report) = unsafe parse(text, as: mode)
        guard code == SQLITE_OK else {
          switch report.refusal {
          case .transactionControl: return .failure(.transactionControl(sql: sql))
          case .connectionSetting: return .failure(.connectionSetting(sql: sql))
          case nil: return .failure(failure(code, for: sql))
          }
        }
        guard let statement = made else { return .failure(.noStatement(sql: sql)) }
        // `end` points into `text`, whose last byte is the NUL that ends it: past the statement's `;`, else at the NUL
        let length = unsafe end.map { unsafe $0 - text } ?? sql.utf8.count
        if let end = unsafe end, unsafe end.pointee != 0 {
          let (code, second, _, _) = unsafe parse(end, as: .tail)
          if code != SQLITE_OK || second != nil {
            unsafe second?.finalize()
            unsafe statement.finalize()
            return .failure(.severalStatements(sql: sql))
          }
        }
        return .success(
          Parsed(
            statement: statement, makesSchema: report.makesSchema, altersTable: report.altersTable,
            firstWrite: report.firstWrite, length: length))
      }
    return try prepared.get()
  }

  private func parse(_ text: UnsafePointer<CChar>, as mode: ParseMode)
    -> (code: Int32, statement: Statement?, tail: UnsafePointer<CChar>?, report: ParseReport)
  {
    authorizer.mode = mode
    authorizer.report = ParseReport()
    defer { authorizer.mode = .body }
    var statement: OpaquePointer?
    var tail: UnsafePointer<CChar>?
    let code = unsafe sqlite3_prepare_v3(handle, text, -1, 0, &statement, &tail)
    return unsafe (code, statement.map { unsafe Statement($0) }, unsafe tail, authorizer.report)
  }

  /// The names of the result's columns.
  func check(_ sql: String, pieces: [String]) throws(SQLiteError) -> [String] {
    // never a kept statement: SQLite parses one of those again only when it is stepped, so a column renamed since
    // would pass
    let parsed = try makeStatement(sql, pieces: pieces)
    defer { unsafe parsed.statement.finalize() }
    return parsed.returnsRows ? parsed.statement.columnNames : []
  }

  private func checkParameters(of statement: Statement, sql: String, valueCount: Int)
    throws(SQLiteError)
  {
    switch SQL.parameterFault(names: statement.parameterNames, valueCount: valueCount) {
    case nil: break
    case .valueNotAParameter(let valueNumber):
      throw .valueNotAParameter(sql: sql, valueNumber: valueNumber)
    case .handParameter: throw .handParameter(sql: sql)
    }
  }

  private func bind(
    _ binds: [(any SQLiteConvertible)?], to statement: Statement, sql: String
  )
    throws(SQLiteError)
  {
    try checkParameters(of: statement, sql: sql, valueCount: binds.count)
    for (i, bind) in binds.enumerated() {
      let value: SQLiteValue
      do throws(DateOutOfRange) {
        value = try bind?.sqliteValue ?? .null
      } catch {
        throw .dateOutOfRange(error.date, sql: sql, valueNumber: i + 1)
      }
      if case .real(let number) = value, number.isNaN {
        throw .notANumber(sql: sql, valueNumber: i + 1)
      }
      let code = statement.bind(value, at: Int32(i + 1))
      guard code == SQLITE_OK else { throw failure(code, for: sql) }
    }
  }

  private func failure(_ code: Int32, for sql: String) -> SQLiteError {
    if code & 0xff == SQLITE_INTERRUPT, let limit { return stop(limit, at: sql) }
    let extended = unsafe sqlite3_extended_errcode(handle)
    let failure = SQLiteFailure(
      code: extended & 0xff, extendedCode: extended,
      message: unsafe String(cString: sqlite3_errmsg(handle)), sql: sql, step: .statement)
    switch code & 0xff {
    case SQLITE_BUSY: return .busy(failure)
    case SQLITE_CONSTRAINT: return .constraint(failure)
    default: return .failed(failure)
    }
  }
}
