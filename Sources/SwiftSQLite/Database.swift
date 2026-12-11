// A database file opened with one writer connection and a pool of reader connections in WAL mode. The connections are
// never handed out: a caller gives `write` or `read` a synchronous body, which runs on the connection's own thread
// inside one transaction and is given that transaction's value.

/// How the connections are opened.
public struct SQLiteOptions: Sendable {
  /// The reader connections, each on a thread of its own: the reads that can run at once.
  public var readers = 4
  /// How long a statement waits for another connection's lock (another process's, or a checkpoint) before
  /// `SQLiteError.busy`.
  public var busyTimeout: Duration = .seconds(10)
  /// `PRAGMA foreign_keys`.
  public var foreignKeys = true
  /// `PRAGMA synchronous`: FULL syncs the WAL at each commit, so a committed write survives a power cut; NORMAL
  /// syncs at checkpoints only, and a power cut may lose the last commits (never corrupt the file).
  public var synchronous = Synchronous.full

  public enum Synchronous: String, Sendable {
    case full = "FULL"
    case normal = "NORMAL"
  }

  public init() {}
}

public final class SQLiteDatabase: Sendable {
  private let writer: Lane
  private let readers: Lane

  /// Opens (creating it if needed) the file at `path` in WAL mode: the writer connection first, then the readers.
  /// Blocks the caller while it opens; refuses `:memory:`, the empty path and a file that cannot be put in WAL mode.
  public init(path: String, options: SQLiteOptions = SQLiteOptions()) throws {
    precondition(options.readers >= 1, "a database needs at least one reader connection")
    let writerConnection = try Connection(path: path, writer: true, options: options)
    var readerConnections: [Connection] = []
    do {
      for _ in 0..<options.readers {
        readerConnections.append(try Connection(path: path, writer: false, options: options))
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
  var queuedWrites: Int { writer.queued }
  var queuedReads: Int { readers.queued }

  /// The connections close once the last call has returned.
  deinit {
    writer.close()
    readers.close()
  }

  /// One IMMEDIATE transaction on the writer connection, `body` its only statements, committed when `body` returns
  /// and rolled back when it throws. Writes run one at a time, in the order called. `body` is synchronous: nothing can
  /// be awaited while the write lock is held. A caller cancelled before its write starts gets `CancellationError`
  /// and the body never runs; once started, the body runs to its end and the transaction ends as above.
  public func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) throws -> T) async throws -> T {
    try await writer.perform { connection in
      try connection.control("BEGIN IMMEDIATE")
      let tx = SQLiteWriteTx(connection)
      do {
        let value = try body(tx)
        tx.end()
        // a COMMIT that fails (a deferred foreign key) leaves the transaction open: the catch rolls it back
        try connection.control("COMMIT")
        return value
      } catch {
        tx.end()
        connection.rollbackIfOpen()
        throw error
      }
    }
  }

  /// One snapshot, taken when `body` starts, on one of the reader connections: a write that commits while `body`
  /// runs is not seen by it. Reads run side by side, as many as `SQLiteOptions.readers`. Cancellation as `write`'s.
  public func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) throws -> T) async throws -> T {
    try await readers.perform { connection in
      try connection.control("BEGIN DEFERRED")
      let tx = SQLiteReadTx(connection, writes: false)
      do {
        // a deferred BEGIN takes no snapshot until the first read: read now, so the snapshot is the body's start
        _ = try connection.pragma("PRAGMA schema_version")
        let value = try body(tx)
        tx.end()
        try connection.control("COMMIT")
        return value
      } catch {
        tx.end()
        connection.rollbackIfOpen()
        throw error
      }
    }
  }
}

/// A read's access to its snapshot, given only to `read`'s body (and, as `SQLiteWriteTx`, to `write`'s). It is not
/// Sendable, so it cannot be captured by a Task, and it refuses every use once its body has returned.
public class SQLiteReadTx {
  private var connection: Connection?
  private let writes: Bool

  init(_ connection: Connection, writes: Bool) {
    self.connection = connection
    self.writes = writes
  }

  func end() { connection = nil }

  /// The connection, while the transaction is open.
  func open(_ sql: String) throws(SQLiteError) -> Connection {
    guard let connection else { throw .transactionEnded }
    guard connection.inTransaction else { throw .rolledBack(sql: sql) }
    return connection
  }

  /// Every row of one statement that returns rows.
  public func rows(_ sql: String, _ binds: [(any SQLiteConvertible)?] = []) throws(SQLiteError)
    -> [SQLiteRow]
  {
    try sqlite { try open(sql).run(sql, binds, .rows, readOnly: !writes) }
  }

  /// The one row of a statement that returns at most one, or nil; a second row is refused (`severalRows`), never
  /// dropped.
  public func row(_ sql: String, _ binds: [(any SQLiteConvertible)?] = []) throws(SQLiteError)
    -> SQLiteRow?
  {
    try sqlite { try open(sql).run(sql, binds, .row, readOnly: !writes).first }
  }
}

/// A write's access to its transaction, given only to `write`'s body.
public final class SQLiteWriteTx: SQLiteReadTx {
  private var savepoints = 0

  init(_ connection: Connection) { super.init(connection, writes: true) }

  /// Runs one statement that returns no rows.
  public func execute(_ sql: String, _ binds: [(any SQLiteConvertible)?] = []) throws(SQLiteError) {
    try sqlite { _ = try open(sql).run(sql, binds, .execute, readOnly: false) }
  }

  /// The rowid of the last row this connection inserted.
  public var lastInsertedRowID: Int64 {
    get throws(SQLiteError) { try open("").lastInsertedRowID }
  }

  /// The rows the last INSERT, UPDATE or DELETE changed (a trigger's and a cascade's not counted).
  public var changes: Int {
    get throws(SQLiteError) { try open("").changes }
  }

  /// Runs `body` inside a savepoint: what it changed stays when it returns `.keep`, and is undone when it returns
  /// `.undo` or throws. The transaction goes on either way.
  public func savepoint(_ body: () throws -> SQLiteSavepointEnd) throws {
    let connection = try open("SAVEPOINT")
    savepoints += 1
    let name = "swift_sqlite_\(savepoints)"
    defer { savepoints -= 1 }
    try connection.control("SAVEPOINT \(name)")
    let end: SQLiteSavepointEnd
    do {
      end = try body()
    } catch {
      if connection.inTransaction { try connection.control("ROLLBACK TO \(name)") }
      if connection.inTransaction { try connection.control("RELEASE \(name)") }
      throw error
    }
    if end == .undo { try connection.control("ROLLBACK TO \(name)") }
    try connection.control("RELEASE \(name)")
  }
}

/// What a savepoint's body decides.
public enum SQLiteSavepointEnd: Sendable {
  case keep
  case undo
}

/// The connection's errors are SQLiteError already; this gives them the type.
private func sqlite<T>(_ body: () throws -> T) throws(SQLiteError) -> T {
  do {
    return try body()
  } catch let error as SQLiteError {
    throw error
  } catch {
    preconditionFailure("the connection threw \(error), which is not a SQLiteError")
  }
}
