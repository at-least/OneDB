public import Foundation

/// What the caller expects at the path it opens. Never left unsaid: a path written wrong would be an empty database.
public enum SQLiteFile: Hashable, Sendable {
  /// No file there: `SQLiteError.noFile`, and none is made. An empty one is refused as no database.
  case mustExist
  /// Anything there: `SQLiteError.fileExists`, and it is not touched. Of two processes making one, the second is refused.
  case mustBeNew
  case madeIfMissing
}

public final class SQLiteDatabase: Sendable {
  private let writer: Lane
  private let readers: Lane

  /// Blocks the caller while it opens the file. One that throws after `.mustBeNew` made the file
  /// leaves it there, empty.
  public convenience init(path: String, file: SQLiteFile) throws(SQLiteError) {
    try self.init(path: path, file: file, readers: 4, busyTimeout: .seconds(10))
  }

  init(path: String, file: SQLiteFile, readers readerCount: Int, busyTimeout: Duration)
    throws(SQLiteError)
  {
    let writerConnection = try Connection(writing: path, file: file, busyTimeout: busyTimeout)
    var readerConnections: [Connection] = []
    do throws(SQLiteError) {
      for _ in 0..<readerCount {
        readerConnections.append(
          try Connection(reading: path, busyTimeout: busyTimeout))
      }
    } catch {
      for connection in readerConnections { connection.close() }
      writerConnection.close()
      throw error
    }
    writer = Lane([writerConnection], name: "sqlite writer")
    readers = Lane(readerConnections, name: "sqlite reader")
  }

  var readerCount: Int { readers.threadCount }

  deinit {
    writer.close()
    readers.close()
  }

  /// Returns once the file is no longer open here: the calls already made run first, later ones throw
  /// `SQLiteError.closed`. The writer closes last, which folds the `-wal` file into the database where no other
  /// process has it open.
  public func close() async {
    writer.stopTakingCalls()
    await readers.closeAndWait()
    await writer.closeAndWait()
  }

  /// One IMMEDIATE transaction, rolled back when `body` throws; writes run one at a time, in the order called.
  /// Synchronous, so nothing is awaited while the write lock is held. Cancelled before it starts: `CancellationError`
  /// and the body never runs; once started, it runs to its end.
  ///
  /// `body` runs on the writer's thread, outside the caller's task: a `@TaskLocal` has its default value there and
  /// `Task.isCancelled` is false. Read either before the call, into a constant `body` captures.
  @discardableResult
  public func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) throws -> T) async throws -> T {
    try await writer.perform { connection in
      try Self.write(on: connection, checkingForeignKeys: false, body)
    }
  }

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

  /// For a migration that rebuilds a table others reference: foreign keys are not enforced while `body` runs, so a
  /// DROP deletes no child row; every reference is checked before the commit. Otherwise as `write`.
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

  /// Whether the file has its new size already: not while a read under way still needs the log, and then a later
  /// write brings it. Needs free disk space of about the file's size; the `-wal` file keeps its size until `close()`.
  @discardableResult
  public func vacuum() async throws -> Bool {
    try await writer.perform { connection in try connection.vacuum() }
  }

  /// The pages this database's writes put into the log since it was opened, those of the writes called before this
  /// included: what one write cost is the difference of two.
  public func pagesWritten() async throws -> Int64 {
    try await writer.perform { connection in connection.pagesWritten }
  }

  private static func write<T>(
    on connection: Connection, checkingForeignKeys: Bool, _ body: (SQLiteWriteTx) throws -> T
  ) throws -> T {
    try connection.control("BEGIN IMMEDIATE", during: .beginWrite)
    let tx = SQLiteWriteTx(connection)
    do {
      let value = try run(body, with: tx)
      guard connection.isInTransaction else { throw SQLiteError.rolledBack(sql: nil) }
      if let sql = tx.madeTemporary { throw SQLiteError.connectionSetting(sql: sql) }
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

  /// `tx` ends before its transaction does, so a value that escaped its body never meets a later call's.
  private static func run<Tx: SQLiteReadTx, T>(_ body: (Tx) throws -> T, with tx: Tx) throws -> T {
    defer { tx.end() }
    return try body(tx)
  }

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

  /// One snapshot, taken when `body` starts; reads run side by side. Cancellation, and a `@TaskLocal` in
  /// `body`, as `write`'s.
  ///
  /// Past `limit`, counted from the call, a body still waiting for a reader never runs, and one that started has its
  /// running statement stopped and its later ones refused: `SQLiteError.timedOut`. A body that asks SQLite for
  /// nothing more returns its value, however late.
  public func read<T: Sendable>(
    within limit: Duration? = nil, _ body: @Sendable (SQLiteReadTx) throws -> T
  ) async throws -> T {
    let limit = limit.map(ReadLimit.init)
    return try await readers.perform(within: limit) { connection in
      if let limit, limit.hasPassed { throw limit.neverStarted }
      try connection.control("BEGIN DEFERRED", during: .beginRead)
      let tx = SQLiteReadTx(connection, readOnly: true)
      do {
        // a deferred BEGIN takes no snapshot until the first read: read now, so the snapshot is the body's start
        _ = try connection.pragma("PRAGMA schema_version", during: .beginRead)
        let value =
          if let limit {
            try connection.limited(to: limit) { try Self.run(body, with: tx) }
          } else {
            try Self.run(body, with: tx)
          }
        try connection.control("COMMIT", during: .commit)
        return value
      } catch {
        connection.rollbackIfOpen()
        throw error
      }
    }
  }

  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func read<T: Sendable>(
    within limit: Duration? = nil, _ body: @Sendable (SQLiteReadTx) async throws -> T
  ) async throws -> T {
    fatalError("unavailable")
  }
}

public class SQLiteReadTx {
  private var connection: Connection?
  private let isReadOnly: Bool

  fileprivate init(_ connection: Connection, readOnly: Bool) {
    self.connection = connection
    isReadOnly = readOnly
  }

  fileprivate func end() { connection = nil }

  fileprivate func connection(for sql: String) throws(SQLiteError) -> Connection {
    guard let connection else { throw .transactionEnded }
    try connection.refusePastLimit(sql)
    guard connection.isInTransaction else { throw .rolledBack(sql: sql) }
    return connection
  }

  public func rows(_ sql: SQL) throws(SQLiteError) -> [SQLiteRow] {
    try rows(sql, atMostOne: false, oneColumn: false)
  }

  public func row(_ sql: SQL) throws(SQLiteError) -> SQLiteRow? {
    try rows(sql, atMostOne: true, oneColumn: false).first
  }

  /// Nil for no row and for NULL: where the two differ, `row` is nil for no row alone.
  public func value(_ sql: SQL) throws(SQLiteError) -> Int64? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Int? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Double? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Bool? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> String? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Data? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Date? { try one(sql) }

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

  @available(
    *, unavailable,
    message:
      "a value is read as Int64, Int, Double, Bool, String, Data or Date: read it into an Optional of one of them and convert (an enum's or an id's init(rawValue:)); a column of unknown type is read through tx.row as SQLiteValue"
  )
  public func value<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "values are read as an array of Int64, Int, Double, Bool, String, Data or Date, or of an Optional of one: read them into one of those and convert (an enum's or an id's init(rawValue:))"
  )
  public func values<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  fileprivate func rows(_ sql: SQL, atMostOne: Bool, oneColumn: Bool) throws(SQLiteError)
    -> [SQLiteRow]
  {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: isReadOnly, atMostOne: atMostOne,
      oneColumn: oneColumn)
  }

  private func one<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> T? {
    try rows(sql, atMostOne: true, oneColumn: true).first?.onlyOptional()
  }

  private func column<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> [T] {
    try rows(sql, atMostOne: false, oneColumn: true).map { row throws(SQLiteError) in
      try row.only()
    }
  }

  private func optionalColumn<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> [T?] {
    try rows(sql, atMostOne: false, oneColumn: true).map { row throws(SQLiteError) in
      try row.onlyOptional()
    }
  }

  /// Runs nothing, and makes every refusal a call makes before running but those its values alone show (a NaN, a
  /// Date outside its years) and those of the call (`execute` for rows, a write in a read). The names of the result's
  /// columns, which it returns, tell the call: none for `execute`, one for `value` and `values`.
  @discardableResult
  public func prepare(_ sql: SQL) throws(SQLiteError) -> [String] {
    try connection(for: sql.text).check(sql.text, pieces: sql.pieces)
  }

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
  public func prepare(_ sql: String) throws(SQLiteError) -> [String] { fatalError("unavailable") }
}

public final class SQLiteWriteTx: SQLiteReadTx {
  /// The commit refuses it too: a body that caught `execute`'s refusal keeps nothing outside the file.
  fileprivate var madeTemporary: String?

  fileprivate init(_ connection: Connection) {
    super.init(connection, readOnly: false)
  }

  /// The rows it changed itself: a trigger's and a cascade's not counted, 0 for no INSERT, UPDATE or DELETE.
  @discardableResult
  public func execute(_ sql: SQL) throws(SQLiteError) -> Int {
    let executed = try connection(for: sql.text).execute(
      sql.text, binding: sql.binds, pieces: sql.pieces)
    switch executed {
    case .changed(let rows): return rows
    case .madeTemporary:
      if madeTemporary == nil { madeTemporary = sql.text }
      throw .connectionSetting(sql: sql.text)
    }
  }

  /// The id of the one row inserted, read with an added `RETURNING rowid`: the statement's own, never a trigger's.
  @discardableResult
  public func insert(_ sql: SQL) throws(SQLiteError) -> Int64 {
    let opening = sql.pieces[0].drop(while: \.isWhitespace).prefix { $0.isLetter }.uppercased()
    guard opening == "INSERT" || opening == "REPLACE" else { throw .notAnInsert(sql: sql.text) }
    // on a new line: the statement may end in a `--` comment
    let returning: SQL = "\(sql: sql)\(sql: SQL(trusted: SQL.returningRowid))"
    let inserted: [SQLiteRow]
    do throws(SQLiteError) {
      inserted = try rows(returning, atMostOne: true, oneColumn: true)
    } catch .failed(let failure) where failure.message.hasPrefix("near \"RETURNING\"") {
      throw .notAnInsert(sql: sql.text)
    } catch .failed(let failure) where failure.message == "no such column: rowid" {
      throw .insertWithoutRowid(sql: sql.text)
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
