import CSQLite
public import Foundation

public enum SQLiteStep: Hashable, Sendable {
  case statement
  case beginWrite
  case beginRead
  case commit
  case foreignKeyCheck
  case vacuum
  /// The copy of the rebuilt file from the log after `vacuum()`'s VACUUM, which was committed.
  case vacuumCheckpoint
  case open
  /// The package's own refusal to open: its words in `SQLiteFailure.message`, the code SQLITE_NOTADB (26) where the
  /// file holds no database and SQLITE_MISUSE (21) otherwise.
  case openCheck

  fileprivate func place(_ sql: String) -> String {
    switch self {
    case .statement: "for \(quoted(sql))"
    case .beginWrite: "while starting the write"
    case .beginRead: "while starting the read"
    case .commit: "at the commit"
    case .foreignKeyCheck: "in the check of every foreign key before the commit"
    case .vacuum: "in vacuum()"
    case .vacuumCheckpoint:
      "in vacuum()'s copy of the rebuilt file from the log, after the rebuild was committed: a later write copies it"
    case .open, .openCheck: "while opening the file"
    }
  }
}

public struct SQLiteFailure: Hashable, Sendable {
  public let code: Int32
  public let extendedCode: Int32
  public let message: String
  /// Empty for every step but `statement`: the package's own statements are not the caller's.
  public let sql: String
  public let step: SQLiteStep

  /// The file is of another kind, or empty (SQLITE_NOTADB): found by the open, inside `SQLiteError.cannotOpen`, or
  /// inside `failed` where the file was overwritten since.
  public var isNotADatabase: Bool { code == SQLITE_NOTADB }
  /// The file is a database whose pages contradict each other (SQLITE_CORRUPT): found by the open or by any later
  /// statement that reads them, so inside `cannotOpen` or `failed`.
  public var isCorrupt: Bool { code == SQLITE_CORRUPT }
}

public struct SQLiteForeignKeyViolation: Hashable, Sendable {
  public let table: String
  /// Nil in a WITHOUT ROWID table.
  public let rowID: Int64?
  public let parent: String

  static let listLimit = 100
}

/// Where an INSERT went whose rowid `insert` cannot give back.
public enum SQLiteInsertTarget: Hashable, Sendable {
  case withoutRowid
  /// The row a view's trigger makes is not the statement's own.
  case view
  /// A virtual table's RETURNING gives -1 for a rowid SQLite chose.
  case virtual
  /// Columns named rowid, _rowid_ and oid, which hide the rowid from a RETURNING.
  case rowidNamesTaken
}

/// A body's own errors pass through `read` and `write` as they are.
public enum SQLiteError: Error, Hashable, Sendable, CustomStringConvertible, LocalizedError {
  case busy(SQLiteFailure)
  case constraint(SQLiteFailure)
  case failed(SQLiteFailure)
  case noStatement(sql: String)
  case severalStatements(sql: String)
  case transactionControl(sql: String)
  case connectionSetting(sql: String)
  case nulInSQL(sql: String)
  case notANumber(sql: String, valueNumber: Int)
  case handParameter(sql: String)
  case valueNotAParameter(sql: String, valueNumber: Int)
  case valueOrdersNothing(sql: String, valueNumber: Int)
  case wrongCall(sql: String, returnsRows: Bool)
  case writeInRead(sql: String)
  case severalRows(sql: String)
  case notOneColumn(sql: String, columns: [String])
  case nothingInserted(sql: String)
  case notAnInsert(sql: String)
  case insertWithoutRowid(sql: String, table: SQLiteInsertTarget)
  case notUTF8(column: String, sql: String)
  case noSuchColumn(column: String, sql: String, columns: [String])
  case ambiguousColumn(column: String, sql: String)
  case mismatch(column: String, sql: String, wanted: String, found: SQLiteValue)
  case dateOutOfRange(Date, sql: String, valueNumber: Int)
  case transactionEnded
  case closed
  /// `sql` is nil when the body never ran: the whole limit went by waiting for a reader.
  case timedOut(sql: String?, limit: Duration)
  /// `sql` is nil when the body returned and there was nothing left to commit.
  case rolledBack(sql: String?)
  case foreignKeyViolations([SQLiteForeignKeyViolation])
  case noFile(path: String)
  case fileExists(path: String)
  case cannotOpen(path: String, SQLiteFailure)

  /// - Complexity: O(n) in the columns or the violations the error holds.
  public var description: String {
    switch self {
    case .busy(let failure):
      failure.step == .beginWrite
        ? "the write could not start (\(failure.extendedCode)): \(failure.message); another connection, of this process or another, held this file's write lock for the whole wait of \(SQLiteDatabase.busyTimeoutSeconds) seconds: call again, or end that connection's transaction"
        : "SQLite is busy (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql)); another connection held the lock for the whole wait of \(SQLiteDatabase.busyTimeoutSeconds) seconds: call again, or end that connection's transaction"
    case .constraint(let failure):
      failure.step == .commit
        ? "SQLite refused the commit of this write by a constraint (\(failure.extendedCode)): \(failure.message); a row is left referring to a row that is not there, and nothing was committed: insert the row referred to, or delete the row that refers, before the body returns"
        : "SQLite refused by a constraint (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql))"
          + failure.constraintAdvice
    case .failed(let failure):
      "SQLite failed (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql))"
        + failure.advice
    case .noStatement(let sql):
      "no statement in \(quoted(sql)): give the call one SQL statement"
    case .severalStatements(let sql):
      "more than one statement in one call: \(quoted(sql)); call tx.execute once per statement"
    case .transactionControl(let sql):
      "a body may not begin, commit, roll back or make a savepoint: \(quoted(sql)); the transaction ends with the body, and a throw rolls it back"
    case .connectionSetting(let sql):
      "this statement would change a setting the package fixes, or keep data outside the file: \(quoted(sql)); a body sets only PRAGMA user_version, and keeps its data in the file's own tables (no ATTACH, nothing temporary); to rebuild a table others refer to with foreign keys off, call db.writeWithoutForeignKeys"
    case .nulInSQL(let sql):
      "the SQL holds a NUL character, where SQLite would stop reading: \(quoted(sql)); the NUL came in the literal, in SQL(trusted:) or in \\(identifier:): a text that may hold one is interpolated as \\(value)"
    case .notANumber(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) is a Double that is NaN, which SQLite stores as NULL: interpolate nil, or a number"
    case .handParameter(let sql):
      "\(quoted(sql)) has a parameter written by hand: write each value where it goes as \\(value), never ?, ?1 or :name"
    case .valueNotAParameter(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) stands inside quotes or a comment, where it is text and no parameter: join it in SQL, as in LIKE '%' || \\(value) || '%'"
    case .valueOrdersNothing(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) stands where ORDER BY, GROUP BY or PARTITION BY takes a column, and a value there is a constant that orders nothing: write a column's name as \\(identifier:), and a direction or an expression in the SQL itself"
    case .wrongCall(let sql, let returnsRows):
      returnsRows
        ? "\(quoted(sql)) returns rows: read them with tx.rows or tx.row (one column with tx.values or tx.value), not tx.execute"
        : "\(quoted(sql)) returns no rows: run it with tx.execute inside db.write, not tx.rows or tx.row"
    case .writeInRead(let sql): "\(quoted(sql)) writes: run it inside db.write, not db.read"
    case .notUTF8(let column, let sql):
      "column \(quoted(column)) of \(quoted(sql)) holds TEXT that is not UTF-8, which a String would hold changed: select its bytes with CAST(… AS BLOB) and read them as Data"
    case .severalRows(let sql):
      "\(quoted(sql)) returned more than one row where one is read (tx.row, tx.value, tx.insert): make it give one (a key, or ORDER BY … LIMIT 1), or read tx.rows or tx.values"
    case .notOneColumn(let sql, let columns):
      "\(quoted(sql)) returns \(columns.count) columns (\(columns.map(quoted).joined(separator: ", "))) to tx.value or tx.values, which read one: select the one column, or read the rows with tx.row or tx.rows"
    case .nothingInserted(let sql):
      "\(quoted(sql)) inserted no row, so tx.insert has no id to return: where inserting none is expected (OR IGNORE, ON CONFLICT DO NOTHING, INSERT … SELECT), end the statement with a RETURNING of the row's id (RETURNING \"id\", or RETURNING rowid) and read it with tx.value as an Int64?, which gives nil where no row was inserted"
    case .notAnInsert(let sql):
      "tx.insert runs an INSERT or a REPLACE with no RETURNING of its own, which \(quoted(sql)) is not: run it with tx.execute, or with tx.row or tx.rows when it has a RETURNING"
    case .insertWithoutRowid(let sql, let table):
      switch table {
      case .withoutRowid:
        "\(quoted(sql)) inserts into a WITHOUT ROWID table, which has no rowid for tx.insert to give back: end the INSERT with a RETURNING of the table's key and read it with tx.row"
      case .view:
        "\(quoted(sql)) inserts into a view, whose INSTEAD OF trigger makes the row, and tx.insert gives back only a row its own statement made: insert into the table the view shows"
      case .virtual:
        "\(quoted(sql)) inserts into a virtual table, which gives tx.insert -1 for the rowid SQLite chose: run it with tx.execute and read SELECT last_insert_rowid()"
      case .rowidNamesTaken:
        "\(quoted(sql)) inserts into a table with columns named rowid, _rowid_ and oid, which hide its rowid from tx.insert's RETURNING: rename one of those columns"
      }
    case .noSuchColumn(let column, let sql, let columns):
      "no column \(quoted(column)) in the rows of \(quoted(sql)); its columns are \(columns.map(quoted).joined(separator: ", ")): "
        + (columns.contains { $0.hasPrefix(SQL.parameterPrefix) }
          ? "a value stands where a column's name is wanted, so write the name as \\(identifier:)"
          : "name it with AS")
    case .ambiguousColumn(let column, let sql):
      "column \(quoted(column)) appears more than once in the rows of \(quoted(sql)): give each its own name with AS"
    case .mismatch(let column, let sql, let wanted, let found):
      found == .null
        ? "column \(quoted(column)) of \(quoted(sql)) is NULL: read it as \(wanted)?"
        : "column \(quoted(column)) of \(quoted(sql)) holds \(found.kind), which does not read as \(wanted)\(wanted.hasPrefix("Date") ? " (TEXT YYYY-MM-DD HH:MM:SS.SSS, UTC)" : ""): read it as the type it holds, or convert it in the SQL (the value is in this error's `found`)"
    case .dateOutOfRange(let date, let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) is the Date \(date.timeIntervalSinceReferenceDate) s since 2001, outside years 1601 to 9999, the stored form's range: interpolate a Date inside them, or nil"
    case .closed:
      "the database was closed before this call: call close() after the last call, or open the file again with SQLiteDatabase(path:file:)"
    case .timedOut(let sql, let limit):
      sql.map {
        "this read reached its limit of \(limit) and was stopped at \(quoted($0)): make it read less (a narrower WHERE, an index that serves it), or give db.read(within:) a longer limit"
      }
        ?? (limit <= .zero
          ? "this read was given a limit of \(limit), so its body never ran: give db.read(within:) a limit above zero"
          : "this read waited its whole limit of \(limit) for a free reader, so its body never ran: call again, and give the long reads that hold the readers a limit with db.read(within:)")
    case .transactionEnded:
      "this transaction value was used after its body returned: use it only inside the body it was given to"
    case .rolledBack(let sql):
      sql.map {
        "SQLite rolled this transaction back after an earlier error, so \(quoted($0)) was not run: do not catch that error inside the body, or throw it again"
      }
        ?? "SQLite rolled this transaction back after an error the body caught, so nothing was committed: do not catch that error inside the body, or throw it again"
    case .foreignKeyViolations(let violations):
      "rows refer to rows that are not there, so nothing was committed: "
        + violations.map {
          "\(quoted($0.table)) rowid \($0.rowID.map(String.init) ?? "none") refers to \(quoted($0.parent))"
        }.joined(separator: "; ")
        + (violations.count == SQLiteForeignKeyViolation.listLimit
          ? "; the list stops at \(SQLiteForeignKeyViolation.listLimit) rows, and more may refer so"
          : "")
        + "; copy every row the others refer to into the rebuilt table, or delete or repoint those that refer"
    case .noFile(let path):
      "no file is at \(quoted(path)), which was opened as .mustExist: give the path the database is at, or make one there, in a folder that is there, with SQLiteDatabase(path: \(path.debugDescription), file: .mustBeNew)"
    case .fileExists(let path):
      "something is at \(quoted(path)) already, where .mustBeNew makes a file: give a path where nothing is, or open the database there with SQLiteDatabase(path: \(path.debugDescription), file: .mustExist)"
    case .cannotOpen(let path, let failure):
      if failure.step == .openCheck {
        "cannot open \(quoted(path)): \(failure.message)"
      } else if failure.code == SQLITE_BUSY {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.message); another connection holds its lock for longer than the wait of \(SQLiteDatabase.busyTimeoutSeconds) seconds: end the program that has the file open, or open again"
      } else {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.message); \(failure.adviceOnOpening)"
      }
    }
  }
}

extension SQLiteError {
  /// - Complexity: O(n) in the columns or the violations the error holds.
  public var errorDescription: String? { description }
}

extension SQLiteFailure {
  /// What to do about a failure, each way that its words point to, as `; …`.
  fileprivate var advice: String {
    var ways: [String] = []
    if message.hasPrefix("near \"\(SQL.parameterPrefix)") {
      ways.append(
        "if a value stands there where SQLite takes no parameter, write a table's or column's name as \\(identifier:), a part of the statement as \\(sql:), an integer as \\(literal:)"
      )
    }
    if message.hasSuffix("cannot use variables")
      || message == "parameters are not allowed in views"
    {
      ways.append(
        "the body of a trigger or a view takes no value: write an integer there as \\(literal:), any other in the SQL itself"
      )
    }
    if message.hasPrefix("parameters prohibited in") {
      ways.append(
        "an expression the schema keeps (a CHECK, a generated column, an index) takes no value: write an integer there as \\(literal:), any other in the SQL itself"
      )
    }
    // SQLite's words do not say what in the DEFAULT is not constant
    if message.hasPrefix("default value of column"), sql.contains(SQL.parameterPrefix) {
      ways.append(
        "if a value stands in that DEFAULT, which the schema keeps and which takes none, write an integer there as \\(literal:), any other in the SQL itself"
      )
    }
    if message.hasPrefix("near \"SELECT\""), sql.contains(SQL.listOpening) {
      ways.append("if a list stands there, write it inside parentheses, as in IN (\\(ids))")
    }
    if message.hasPrefix("cannot VACUUM") { ways.append("call db.vacuum() outside any write") }
    if code == SQLITE_LOCKED {
      ways.append("this statement cannot run inside a transaction, which every body is")
    }
    if message.hasPrefix("foreign key mismatch") {
      ways.append(
        "a foreign key refers to columns that are not its table's PRIMARY KEY and have no UNIQUE index: refer to the key, or make a UNIQUE index of those columns first"
      )
    }
    if let way = wayOutsideTheStatement { ways.append(way) }
    // a vacuum's checkpoint says in its place that a later write does what it did not
    if ways.isEmpty, step != .vacuumCheckpoint {
      ways.append(
        "SQLite's words above are all that is known: check "
          + (step == .statement
            ? "the statement, its values, and the tables and columns it names"
            : "the file and what else has it open") + " against them")
    }
    return ways.map { "; \($0)" }.joined()
  }

  /// For a result that comes from the file, its disk or the memory, whatever the statement.
  private var wayOutsideTheStatement: String? {
    switch code {
    case SQLITE_NOMEM: "read fewer or smaller rows at a time, or give this process more memory"
    case SQLITE_FULL:
      "free space on the disk the file is on, and on that of the temporary folder, where a VACUUM or the sort of a large result writes"
    case SQLITE_READONLY: "make the file and its folder writable for this process"
    case SQLITE_CORRUPT:
      "the file is damaged: restore it from a copy, or take out what can be read with .recover of the sqlite3 program"
    case SQLITE_NOTADB:
      "something wrote over the file since it was opened: restore it from a copy"
    case SQLITE_IOERR where step != .vacuumCheckpoint:
      "look at the disk the file is on, and whether something moved or deleted the file or its -wal while it was open"
    default: nil
    }
  }

  fileprivate var adviceOnOpening: String {
    if [SQLITE_NOMEM, SQLITE_FULL, SQLITE_CORRUPT].contains(code), let way = wayOutsideTheStatement
    {
      return way
    }
    return switch code {
    case SQLITE_IOERR:
      "look at the disk the file is on, and at what stands at its path with -wal and with -shm after it: SQLite makes a file at each, so no directory may be there, and this process must be allowed to read and write them"
    default:
      "its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
    }
  }

  fileprivate var constraintAdvice: String {
    if message == "FOREIGN KEY constraint failed" {
      return
        "; a row would refer to a row that is not there: insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
    }
    if extendedCode == Self.refusedByATrigger {
      return
        "; a trigger refused it, and the words are the trigger's: look at the triggers of the table written to"
    }
    return
      "; change the values, or the rows already there that conflict, to meet the constraint named"
  }

  /// SQLITE_CONSTRAINT_TRIGGER, a macro Swift does not import.
  private static let refusedByATrigger = SQLITE_CONSTRAINT | (7 << 8)
}

private func quoted(_ text: String) -> String { "`\(text)`" }
