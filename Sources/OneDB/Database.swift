import Foundation

public final class SQLiteDatabase: Sendable {
  private let writer: Lane
  private let readers: Lane

  /// Opens (creating it if needed) the file at `path` in WAL mode, with four reader connections and a wait of ten
  /// seconds for another connection's lock before `SQLiteError.busy`; foreign keys are enforced (Package.swift's define) and
  /// each commit is synced (SQLite's default). Blocks the caller while it opens; refuses `:memory:`, the empty path, a path
  /// holding a NUL, a file this process may not write and a file that cannot be put in WAL mode.
  public convenience init(path: String) throws(SQLiteError) {
    try self.init(path: path, readers: 4, busyTimeout: .seconds(10))
  }

  /// The tests' way to another reader count and wait.
  init(path: String, readers readerCount: Int, busyTimeout: Duration) throws(SQLiteError) {
    let writerConnection = try Connection(path: path, writer: true, busyTimeout: busyTimeout)
    var readerConnections: [Connection] = []
    do throws(SQLiteError) {
      for _ in 0..<readerCount {
        readerConnections.append(
          try Connection(path: path, writer: false, busyTimeout: busyTimeout))
      }
    } catch {
      for connection in readerConnections { connection.close() }
      writerConnection.close()
      throw error
    }
    writer = Lane([writerConnection], name: "sqlite writer")
    readers = Lane(readerConnections, name: "sqlite reader")
  }

  /// The tests' way to know a call is queued.
  var queuedWrites: Int { writer.queuedCount }
  var queuedReads: Int { readers.queuedCount }
  var readerCount: Int { readers.threadCount }

  /// Without `close`, the connections close some time after the last reference goes, each on its own thread.
  deinit {
    writer.close()
    readers.close()
  }

  /// Closes every connection and returns once the file is no longer open here: the calls already made run first,
  /// and each made after this one throws `SQLiteError.closed`. The writer closes last, which empties the log file
  /// beside the database (`-wal`) into it and removes it, where no other process has the file open. A second call
  /// returns at once.
  public func close() async {
    writer.stopTakingCalls()
    await readers.closeAndWait()
    await writer.closeAndWait()
  }

  /// One IMMEDIATE transaction on the writer connection, `body` its only statements, committed when `body` returns
  /// and rolled back when it throws. Writes run one at a time, in the order called. `body` is synchronous: nothing can
  /// be awaited while the write lock is held. A caller cancelled before its write starts gets `CancellationError`
  /// and the body never runs; once started, the body runs to its end and the transaction ends as above. The result
  /// may go unused: a body of one `execute` returns its count.
  @discardableResult
  public func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) throws -> T) async throws -> T {
    try await writer.perform { connection in
      try Self.write(on: connection, checkingForeignKeys: false, body)
    }
  }

  /// A body that awaits. Without this, swiftc says only that an async function was passed where a synchronous one is
  /// expected.
  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) async throws -> T) async throws
    -> T
  {
    fatalError("unavailable")
  }

  /// A write for a migration that rebuilds a table others reference (create the new one, copy, DROP the old, RENAME):
  /// foreign keys are not enforced while `body` runs, so the DROP deletes no child row and runs no ON DELETE action.
  /// Before the commit every reference in the file is checked, and a row left referring to nothing throws
  /// `SQLiteError.foreignKeyViolations` and rolls everything back. Otherwise as `write`; enforcement is on again
  /// when the call returns, however it ended.
  @discardableResult
  public func writeWithoutForeignKeys<T: Sendable>(
    _ body: @Sendable (SQLiteWriteTx) throws -> T
  ) async throws -> T {
    try await writer.perform { connection in
      // SQLite takes this PRAGMA only outside a transaction
      try connection.control("PRAGMA foreign_keys = OFF", during: .beginWrite)
      defer { connection.enforceForeignKeys() }
      return try Self.write(on: connection, checkingForeignKeys: true, body)
    }
  }

  /// Rebuilds the file without the pages its deleted rows left free, so that it takes the space its rows need: what
  /// follows a large deletion. SQLite runs VACUUM in no transaction, so no body can; it runs here on the writer
  /// connection, in its turn among the writes, and needs free disk space of about the file's size while it runs.
  /// Reads go on beside it and it waits for none. The file has its new size once the log has been copied into it,
  /// which is done before this returns unless a read under way still needs the log: then at a later write. The log
  /// file beside it (`-wal`) is not made smaller, by this or by anything while the database is open: it keeps the
  /// size of the largest write since, and goes at `close()`. Returns whether the file has its new size already.
  @discardableResult
  public func vacuum() async throws -> Bool {
    try await writer.perform { connection in
      try connection.control("VACUUM", during: .vacuum)
      // the rebuilt pages are in the log until a checkpoint
      return try connection.checkpoint(during: .vacuum)
    }
  }

  private static func write<T>(
    on connection: Connection, checkingForeignKeys: Bool, _ body: (SQLiteWriteTx) throws -> T
  ) throws -> T {
    try connection.control("BEGIN IMMEDIATE", during: .beginWrite)
    let notes = WriteNotes()
    let tx = SQLiteWriteTx(connection, notes: notes)
    do {
      let value = try run(body, with: tx)
      guard connection.isInTransaction else { throw SQLiteError.rolledBack(sql: nil) }
      if let sql = notes.madeTemporary { throw SQLiteError.connectionSetting(sql: sql) }
      if checkingForeignKeys {
        let violations = try connection.foreignKeyViolations()
        guard violations.isEmpty else { throw SQLiteError.foreignKeyViolations(violations) }
      }
      // a COMMIT that fails (a deferred foreign key) leaves the transaction open: the catch rolls it back
      try connection.control("COMMIT", during: .commit)
      return value
    } catch {
      connection.rollbackIfOpen()
      throw error
    }
  }

  /// Runs `body` with `tx`, then ends `tx`: it is ended before its transaction is, so a value that escaped its body
  /// never meets a later call's transaction.
  private static func run<Tx: SQLiteReadTx, T>(_ body: (Tx) throws -> T, with tx: Tx) throws -> T {
    defer { tx.end() }
    return try body(tx)
  }

  /// A body that awaits. Without this, swiftc says only that an async function was passed where a synchronous one is
  /// expected.
  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func writeWithoutForeignKeys<T: Sendable>(
    _ body: @Sendable (SQLiteWriteTx) async throws -> T
  ) async throws -> T {
    fatalError("unavailable")
  }

  /// One snapshot, taken when `body` starts, on one of the reader connections: a write that commits while `body`
  /// runs is not seen by it. Reads run side by side, as many as the reader connections. Cancellation as `write`'s.
  public func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) throws -> T) async throws -> T {
    try await readers.perform { connection in
      try connection.control("BEGIN DEFERRED", during: .beginRead)
      // no notes: a read makes nothing temporary
      let tx = SQLiteReadTx(connection, notes: nil)
      do {
        // a deferred BEGIN takes no snapshot until the first read: read now, so the snapshot is the body's start
        _ = try connection.pragma("PRAGMA schema_version", during: .beginRead)
        let value = try Self.run(body, with: tx)
        try connection.control("COMMIT", during: .commit)
        return value
      } catch {
        connection.rollbackIfOpen()
        throw error
      }
    }
  }

  /// A body that awaits. Without this, swiftc says only that an async function was passed where a synchronous one is
  /// expected.
  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) async throws -> T) async throws
    -> T
  {
    fatalError("unavailable")
  }
}

final class WriteNotes {
  var madeTemporary: String?
}

/// A read's access to its snapshot, given only to `read`'s body (and, as `SQLiteWriteTx`, to `write`'s). It is not
/// Sendable, so it cannot be captured by a Task, and it refuses every use once its body has returned.
public class SQLiteReadTx {
  private var connection: Connection?
  /// What a write notes for its commit. Nil in a read: every call that returns rows passes `readOnly` by it.
  fileprivate let notes: WriteNotes?

  fileprivate init(_ connection: Connection, notes: WriteNotes?) {
    self.connection = connection
    self.notes = notes
  }

  fileprivate func end() { connection = nil }

  fileprivate func connection(for sql: String) throws(SQLiteError) -> Connection {
    guard let connection else { throw .transactionEnded }
    guard connection.isInTransaction else { throw .rolledBack(sql: sql) }
    return connection
  }

  /// Every row of one statement that returns rows.
  public func rows(_ sql: SQL) throws(SQLiteError) -> [SQLiteRow] {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: notes == nil, atMostOne: false,
      oneColumn: false)
  }

  /// The one row of a statement that returns at most one, or nil; a second row is refused (`severalRows`), never
  /// dropped.
  public func row(_ sql: SQL) throws(SQLiteError) -> SQLiteRow? {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: notes == nil, atMostOne: true,
      oneColumn: false
    ).first
  }

  /// The one value of a statement that returns one column and at most one row, as the type the place it is read
  /// into asks for: nil when there is no row and when the value is NULL. A second row is refused (`severalRows`)
  /// and so is a second column (`notOneColumn`).
  public func value(_ sql: SQL) throws(SQLiteError) -> Int64? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Int? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Double? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Bool? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> String? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Data? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Date? { try one(sql) }

  /// The value of every row of a statement that returns one column; a second column is refused (`notOneColumn`).
  /// Read into an array of Optionals, a NULL is nil; into any other, a NULL is refused (`mismatch`).
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int64] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Double] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Bool] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [String] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Data] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Date] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int64?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Double?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Bool?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [String?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Data?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Date?] { try optionalColumn(sql) }

  /// Any other type: refused where it is written, with the fix.
  @available(
    *, unavailable,
    message:
      "a value is read as Int64, Int, Double, Bool, String, Data or Date: read it into an Optional of one of them and convert (an enum's or an id's init(rawValue:)); a column of unknown type is read through tx.row as SQLiteValue"
  )
  public func value<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  /// Any other type: refused where it is written, with the fix.
  @available(
    *, unavailable,
    message:
      "values are read as an array of Int64, Int, Double, Bool, String, Data or Date, or of an Optional of one: read them into one of those and convert (an enum's or an id's init(rawValue:))"
  )
  public func values<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  fileprivate func rowsOfOneColumn(_ sql: SQL, atMostOne: Bool) throws(SQLiteError) -> [SQLiteRow] {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: notes == nil,
      atMostOne: atMostOne, oneColumn: true)
  }

  private func one<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> T? {
    try rowsOfOneColumn(sql, atMostOne: true).first?.onlyOptional()
  }

  private func column<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> [T] {
    try rowsOfOneColumn(sql, atMostOne: false).map { row throws(SQLiteError) in try row.only() }
  }

  private func optionalColumn<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> [T?] {
    try rowsOfOneColumn(sql, atMostOne: false).map { row throws(SQLiteError) in
      try row.onlyOptional()
    }
  }

  /// Checks one statement as a call would before SQLite runs it, and runs nothing: its tables and columns are
  /// resolved against the schema as it stands in this transaction, and every refusal a call makes before running
  /// is made here, but those its values alone show (a NaN, a Date outside its years) and those that depend on the call
  /// (`execute` for rows, a write in a read). For a test that prepares every statement of a program, the ones no test runs included.
  public func prepare(_ sql: SQL) throws(SQLiteError) {
    try connection(for: sql.text).check(sql.text, pieces: sql.pieces)
  }

  /// A String is no statement. Without this, swiftc says only that a String is no SQL, and `SQL(trusted:)` is the
  /// nearest thing that builds.
  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func rows(_ sql: String) throws(SQLiteError) -> [SQLiteRow] { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func row(_ sql: String) throws(SQLiteError) -> SQLiteRow? { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  @_disfavoredOverload
  public func value<T>(_ sql: String) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  @_disfavoredOverload
  public func values<T>(_ sql: String) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func prepare(_ sql: String) throws(SQLiteError) { fatalError("unavailable") }
}

/// A write's access to its transaction, given only to `write`'s body.
public final class SQLiteWriteTx: SQLiteReadTx {
  fileprivate init(_ connection: Connection, notes: WriteNotes) {
    super.init(connection, notes: notes)
  }

  /// Runs one statement that returns no rows; the rows it changed itself (a trigger's and a cascade's not counted;
  /// 0 for a statement that is no INSERT, UPDATE or DELETE).
  @discardableResult
  public func execute(_ sql: SQL) throws(SQLiteError) -> Int {
    try connection(for: sql.text).execute(
      sql.text, binding: sql.binds, pieces: sql.pieces, notes: notes)
  }

  /// Runs one INSERT of one row and returns the row's id: the statement, which begins with INSERT or REPLACE and
  /// has no RETURNING, is given `RETURNING rowid`, so the id is the statement's own, never a trigger's or an earlier
  /// insert's; an error's SQL shows it so. An INSERT that inserted no row (OR IGNORE, ON
  /// CONFLICT DO NOTHING, a SELECT that gave none) is refused (`nothingInserted`) and one that inserted several
  /// (`severalRows`): such a one is run with `row` or `rows` and a RETURNING of its own.
  @discardableResult
  public func insert(_ sql: SQL) throws(SQLiteError) -> Int64 {
    let opening = sql.pieces[0].drop(while: \.isWhitespace).prefix { $0.isLetter }.uppercased()
    guard opening == "INSERT" || opening == "REPLACE" else { throw .notAnInsert(sql: sql.text) }
    // on a new line: the statement may end in a `--` comment
    let returning: SQL = "\(sql: sql)\(sql: SQL(trusted: SQL.returningRowid))"
    let inserted: [SQLiteRow]
    do throws(SQLiteError) {
      inserted = try rowsOfOneColumn(returning, atMostOne: true)
    } catch .failed(let failure) where failure.message.hasPrefix("near \"RETURNING\"") {
      throw .notAnInsert(sql: sql.text)
    }
    guard let row = inserted.first else { throw .nothingInserted(sql: sql.text) }
    return try row.only()
  }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func execute(_ sql: String) throws(SQLiteError) -> Int { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func insert(_ sql: String) throws(SQLiteError) -> Int64 { fatalError("unavailable") }
}
