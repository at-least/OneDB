// A database file opened with one writer connection and a pool of reader connections in WAL mode. The connections are
// never handed out: a caller gives `write` or `read` a synchronous body, which runs on the connection's own thread
// inside one transaction and is given that transaction's value.

public final class SQLiteDatabase: Sendable {
  private let writer: Lane
  private let readers: Lane

  /// Opens (creating it if needed) the file at `path` in WAL mode, with four reader connections and a wait of ten
  /// seconds for another connection's lock before `SQLiteError.busy`; foreign keys are enforced and each commit is
  /// synced (Package.swift's defines). Blocks the caller while it opens; refuses `:memory:`, the empty path and a file
  /// that cannot be put in WAL mode.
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

  /// Calls waiting for the writer and for a reader: the tests' way to know a call is queued.
  var queuedWrites: Int { writer.queuedCount }
  var queuedReads: Int { readers.queuedCount }
  var readerCount: Int { readers.threadCount }

  /// The connections close once the last call has returned.
  deinit {
    writer.close()
    readers.close()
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
      try connection.control("PRAGMA foreign_keys = OFF")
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
  /// size of the largest write since, and goes when the database is closed.
  public func vacuum() async throws {
    try await writer.perform { connection in
      try connection.control("VACUUM")
      // the rebuilt pages are in the log until a checkpoint. PASSIVE: any other kind waits, with every write queued
      // behind it, for a read under way
      _ = try connection.pragma("PRAGMA wal_checkpoint(PASSIVE)")
    }
  }

  private static func write<T>(
    on connection: Connection, checkingForeignKeys: Bool, _ body: (SQLiteWriteTx) throws -> T
  ) throws -> T {
    try connection.control("BEGIN IMMEDIATE")
    let notes = WriteNotes()
    // once the transaction has ended, however it ended
    defer { if notes.setsDeferral { connection.forgetKept() } }
    let tx = SQLiteWriteTx(connection, notes: notes)
    do {
      let value = try run(body, with: tx)
      // a body that caught the error SQLite rolled back on has nothing left to commit
      guard connection.inTransaction else { throw SQLiteError.rolledBack(sql: "COMMIT") }
      // a body that caught that refusal still commits nothing temporary
      if let sql = notes.madeTemporary { throw SQLiteError.connectionSetting(sql: sql) }
      if checkingForeignKeys {
        let violations = try connection.foreignKeyViolations()
        guard violations.isEmpty else { throw SQLiteError.foreignKeyViolations(violations) }
      }
      // a COMMIT that fails (a deferred foreign key) leaves the transaction open: the catch rolls it back
      try connection.control("COMMIT")
      return value
    } catch {
      connection.rollbackIfOpen()
      throw error
    }
  }

  /// Runs `body` with its transaction's value, which refuses every use once `body` has returned or thrown: before
  /// the transaction itself is ended, so a value that escaped its body never meets a later call's transaction.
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
      try connection.control("BEGIN DEFERRED")
      // no notes: a read makes nothing temporary, and a deferral its statement set ends with its transaction on a
      // connection that writes nothing
      let tx = SQLiteReadTx(connection, notes: nil)
      do {
        // a deferred BEGIN takes no snapshot until the first read: read now, so the snapshot is the body's start
        _ = try connection.pragma("PRAGMA schema_version")
        let value = try Self.run(body, with: tx)
        try connection.control("COMMIT")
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

/// What the statements of one write left for its end: made when the write begins, read when its body has returned.
final class WriteNotes {
  /// The first statement of the write that left something in the temporary schema.
  var madeTemporary: String?
  /// A statement of the write gave `PRAGMA defer_foreign_keys` an argument. SQLite decides while it parses a
  /// statement whether a foreign key's RESTRICT acts at once or at the commit, by `PRAGMA defer_foreign_keys` as it
  /// stands then. Setting it makes SQLite parse every statement again; the end of the transaction, which sets it
  /// back, does not: a statement kept from a write that deferred would defer in every later one. So the statements
  /// kept are dropped when such a write ends.
  var setsDeferral = false
}

/// A read's access to its snapshot, given only to `read`'s body (and, as `SQLiteWriteTx`, to `write`'s). It is not
/// Sendable, so it cannot be captured by a Task, and it refuses every use once its body has returned.
public class SQLiteReadTx {
  private var connection: Connection?
  /// Those of the write this is the transaction of; nil in a read, whose statements may not write.
  fileprivate let notes: WriteNotes?

  fileprivate init(_ connection: Connection, notes: WriteNotes?) {
    self.connection = connection
    self.notes = notes
  }

  fileprivate func end() { connection = nil }

  /// The connection, while the transaction is open.
  fileprivate func connection(for sql: String) throws(SQLiteError) -> Connection {
    guard let connection else { throw .transactionEnded }
    guard connection.inTransaction else { throw .rolledBack(sql: sql) }
    return connection
  }

  /// Every row of one statement that returns rows.
  public func rows(_ sql: SQL) throws(SQLiteError) -> [SQLiteRow] {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: notes == nil, atMostOne: false,
      notes: notes)
  }

  /// The one row of a statement that returns at most one, or nil; a second row is refused (`severalRows`), never
  /// dropped.
  public func row(_ sql: SQL) throws(SQLiteError) -> SQLiteRow? {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: notes == nil, atMostOne: true,
      notes: notes
    ).first
  }

  /// A String is no statement. Without this, swiftc says only that a String is no SQL, and `SQL(trusted:)` is the
  /// nearest thing that builds.
  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func rows(_ sql: String) throws(SQLiteError) -> [SQLiteRow] { fatalError("unavailable") }

  /// A String is no statement. Without this, swiftc says only that a String is no SQL, and `SQL(trusted:)` is the
  /// nearest thing that builds.
  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func row(_ sql: String) throws(SQLiteError) -> SQLiteRow? { fatalError("unavailable") }
}

/// A write's access to its transaction, given only to `write`'s body.
public final class SQLiteWriteTx: SQLiteReadTx {
  fileprivate init(_ connection: Connection, notes: WriteNotes) {
    super.init(connection, notes: notes)
  }

  /// Runs one statement that returns no rows; the rows it changed itself (a trigger's and a cascade's not counted;
  /// 0 for a statement that is no INSERT, UPDATE or DELETE). The id of an inserted row is read with RETURNING,
  /// through `row`: `try tx.row("INSERT … RETURNING \"id\"")?["id"]`, nil when the statement inserted none (read
  /// into an Optional, a column that is NULL is nil too).
  @discardableResult
  public func execute(_ sql: SQL) throws(SQLiteError) -> Int {
    try connection(for: sql.text).execute(
      sql.text, binding: sql.binds, pieces: sql.pieces, notes: notes)
  }

  /// A String is no statement. Without this, swiftc says only that a String is no SQL, and `SQL(trusted:)` is the
  /// nearest thing that builds.
  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func execute(_ sql: String) throws(SQLiteError) -> Int { fatalError("unavailable") }

  /// Not offered. Without this, swiftc says of a body that calls it only that its result does not fit, at another
  /// line.
  @available(
    *, unavailable,
    message:
      "there is no insert: end the INSERT with RETURNING and read the row, as in try tx.row(…)?[…] (nil when no row was inserted)"
  )
  public func insert(_ sql: SQL) throws(SQLiteError) -> Int64 { fatalError("unavailable") }
}
