// What SQLite refuses, and what this package refuses before SQLite sees it: each case's words name the fix.
import Foundation

/// SQLite's own answer to a call: its result code, extended code and message, and the SQL that was running.
public struct SQLiteFailure: Hashable, Sendable {
  /// The primary result code (SQLITE_BUSY is 5, SQLITE_CONSTRAINT 19).
  public let code: Int32
  /// The extended result code (SQLITE_CONSTRAINT_FOREIGNKEY is 787).
  public let extendedCode: Int32
  /// sqlite3_errmsg's words.
  public let message: String
  /// The statement that failed, as the caller wrote it; empty for a failure outside a statement (opening the file).
  public let sql: String
}

/// Everything this package throws. A body's own errors pass through `read` and `write` as they are.
public enum SQLiteError: Error, Hashable, Sendable, CustomStringConvertible {
  /// SQLITE_BUSY or SQLITE_LOCKED: another connection held the lock past the busy timeout.
  case busy(SQLiteFailure)
  /// SQLITE_CONSTRAINT and its extended codes: a NOT NULL, CHECK, UNIQUE, PRIMARY KEY, FOREIGN KEY or trigger refusal.
  case constraint(SQLiteFailure)
  /// Any other code SQLite returned.
  case failed(SQLiteFailure)
  /// One call was given more than one statement: SQLite would run the first and drop the rest.
  case severalStatements(sql: String)
  /// A body's statement would begin, commit, roll back or make a savepoint: `write` owns the transaction.
  case transactionControl(sql: String)
  /// The binds given are not as many as the statement's parameters.
  case bindCount(sql: String, parameters: Int, binds: Int)
  /// `execute` was given a statement that returns rows, or `rows` one that returns none.
  case wrongCall(sql: String, returnsRows: Bool)
  /// A read's statement would write.
  case writeInRead(sql: String)
  /// `row` found a second row.
  case severalRows(sql: String)
  /// No column of the result has the name read.
  case noSuchColumn(column: String, sql: String, columns: [String])
  /// More than one column of the result has the name read.
  case ambiguousColumn(column: String, sql: String)
  /// The stored value does not fit the type read: NULL into a non-Optional, TEXT into an Int64, a REAL into an Int.
  case mismatch(column: String, sql: String, wanted: String, found: SQLiteValue)
  /// A Date outside the years a stored time is written for.
  case dateOutOfRange(Date)
  /// The transaction value was used after its body returned.
  case transactionEnded
  /// SQLite rolled the transaction back by itself after an error the body caught (a full disk, an I/O error): its
  /// earlier statements are undone, and nothing more runs in it.
  case rolledBack(sql: String)
  /// The path names no file: `:memory:` and the empty path give each connection a database of its own.
  case noFile(path: String)
  /// The file holds migrations the program does not know: a later build wrote it.
  case unknownMigrations([String])
  /// Two migrations of one list share a name.
  case duplicateMigration(String)
  /// The file is not in WAL mode after asking for it (an in-memory or read-only file).
  case notWAL(path: String, journalMode: String)

  public var description: String {
    switch self {
    case .busy(let f):
      "SQLite is busy (\(f.extendedCode)): \(f.message), for \(quoted(f.sql)); another connection held the lock past the busy timeout"
    case .constraint(let f):
      "SQLite refused by a constraint (\(f.extendedCode)): \(f.message), for \(quoted(f.sql))"
    case .failed(let f): "SQLite failed (\(f.extendedCode)): \(f.message), for \(quoted(f.sql))"
    case .severalStatements(let sql):
      "more than one statement in one call: \(quoted(sql)); call execute once per statement"
    case .transactionControl(let sql):
      "a body may not begin, commit, roll back or make a savepoint: \(quoted(sql)); write's transaction ends with the body (throw to roll it back), and tx.savepoint makes a savepoint"
    case .bindCount(let sql, let parameters, let binds):
      "\(quoted(sql)) has \(parameters) parameters and was given \(binds) binds; give one bind per parameter (?NNN counts once)"
    case .wrongCall(let sql, let returnsRows):
      returnsRows
        ? "\(quoted(sql)) returns rows: read them with tx.rows or tx.row, not execute"
        : "\(quoted(sql)) returns no rows: run it with tx.execute, not rows or row"
    case .writeInRead(let sql): "\(quoted(sql)) writes: run it inside db.write, not db.read"
    case .severalRows(let sql):
      "\(quoted(sql)) returned more than one row to tx.row: make it select one (a key, or ORDER BY … LIMIT 1), or read tx.rows"
    case .noSuchColumn(let column, let sql, let columns):
      "no column \(quoted(column)) in the rows of \(quoted(sql)); its columns are \(columns.map(quoted).joined(separator: ", ")): name it with AS"
    case .ambiguousColumn(let column, let sql):
      "column \(quoted(column)) appears more than once in the rows of \(quoted(sql)): give each its own name with AS"
    case .mismatch(let column, let sql, let wanted, let found):
      found == .null
        ? "column \(quoted(column)) of \(quoted(sql)) is NULL: read it as \(wanted)?"
        : "column \(quoted(column)) of \(quoted(sql)) holds \(found.storageClass) \(found), which is not a \(wanted): read it as the type it holds, or CAST it in the SQL"
    case .dateOutOfRange(let date):
      "the Date \(date.timeIntervalSinceReferenceDate) s since 2001 is outside years 1601 to 9999, the stored form's range"
    case .transactionEnded:
      "this transaction value was used after its body returned: use it only inside the body it was given to"
    case .rolledBack(let sql):
      "SQLite rolled this transaction back after an earlier error, so \(quoted(sql)) was not run: let the error end the body"
    case .noFile(let path):
      "\(quoted(path)) names no file: open a file by its path, which every connection of the database shares"
    case .unknownMigrations(let names):
      "the file holds migrations this program does not know: \(names.joined(separator: ", ")); open it with the build that wrote them"
    case .duplicateMigration(let name):
      "two migrations are named \(quoted(name)): give each its own name"
    case .notWAL(let path, let journalMode):
      "\(path) stays in journal mode \(journalMode) after asking for WAL: open a writable file on a local disk"
    }
  }
}

private func quoted(_ text: String) -> String { "`\(text)`" }
