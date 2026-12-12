import Foundation

/// What was running when a failure came.
public enum SQLiteStep: Hashable, Sendable {
  /// The caller's own statement: `SQLiteFailure.sql` holds it.
  case statement
  /// Starting a write's transaction.
  case beginWrite
  /// Starting a read's transaction.
  case beginRead
  /// Committing a write, or ending a read.
  case commit
  /// The check of every foreign key before the commit of `writeWithoutForeignKeys`.
  case foreignKeyCheck
  /// `vacuum()`.
  case vacuum
  /// Opening the file: SQLite's own answer.
  case open
  /// Opening the file: the package's own refusal, its words in `SQLiteFailure.message` and the code SQLITE_MISUSE (21).
  case openCheck

  /// Where it was, in an error's words; `sql` is the caller's statement.
  func place(_ sql: String) -> String {
    switch self {
    case .statement: "for \(quoted(sql))"
    case .beginWrite: "while starting the write"
    case .beginRead: "while starting the read"
    case .commit: "at the commit"
    case .foreignKeyCheck: "in the check of every foreign key before the commit"
    case .vacuum: "in vacuum()"
    case .open, .openCheck: "while opening the file"
    }
  }
}

/// SQLite's own answer to a call: its result code, extended code and message, and what was running.
public struct SQLiteFailure: Hashable, Sendable {
  /// The primary result code (SQLITE_BUSY is 5, SQLITE_CONSTRAINT 19).
  public let code: Int32
  /// The extended result code (SQLITE_CONSTRAINT_FOREIGNKEY is 787).
  public let extendedCode: Int32
  /// sqlite3_errmsg's words; the package's own for the step `openCheck`.
  public let message: String
  /// The caller's statement, each interpolated value shown as `:value1`, `:value2`, … in order, for the step
  /// `statement`; empty for every other step, whose statements are
  /// the package's own.
  public let sql: String
  /// What was running.
  public let step: SQLiteStep
}

/// A row that refers to a row that is not there.
public struct SQLiteForeignKeyViolation: Hashable, Sendable {
  /// The table holding the row that refers.
  public let table: String
  /// That row's rowid; nil in a WITHOUT ROWID table.
  public let rowID: Int64?
  /// The table it refers to.
  public let parent: String

  /// The most rows `SQLiteError.foreignKeyViolations` lists.
  static let listLimit = 100
}

/// Everything this package throws. A body's own errors pass through `read` and `write` as they are.
public enum SQLiteError: Error, Hashable, Sendable, CustomStringConvertible, LocalizedError {
  /// SQLITE_BUSY: another connection held the lock for the whole wait of ten seconds.
  case busy(SQLiteFailure)
  /// SQLITE_CONSTRAINT and its extended codes: a NOT NULL, CHECK, UNIQUE, PRIMARY KEY, FOREIGN KEY or trigger refusal.
  case constraint(SQLiteFailure)
  /// Any other code SQLite returned.
  case failed(SQLiteFailure)
  /// One call was given no statement: an empty string, blanks or a comment alone.
  case noStatement(sql: String)
  /// One call was given more than one statement: SQLite would run the first and drop the rest.
  case severalStatements(sql: String)
  /// A body's statement would begin, commit, roll back or make a savepoint: `write` owns the transaction.
  case transactionControl(sql: String)
  /// A body's statement would change its connection (a PRAGMA that sets, ATTACH, DETACH, a temporary table, view,
  /// index or trigger): the package configures it.
  case connectionSetting(sql: String)
  /// The text holds a NUL character: SQLite would read the statement only up to it.
  case nulInSQL(sql: String)
  /// A Double that is NaN was interpolated: SQLite would store NULL.
  case notANumber(sql: String, valueNumber: Int)
  /// A parameter was written by hand (`?`, `?1`, `:name`): each value is written where it goes as `\(value)`.
  case handParameter(sql: String)
  /// The interpolated value numbered `valueNumber` (from 1) is no parameter where it stands: inside a quoted string or a
  /// comment it is text.
  case valueNotAParameter(sql: String, valueNumber: Int)
  /// The interpolated value numbered `valueNumber` (from 1) stands where ORDER BY or GROUP BY begins its list: bound,
  /// it is a constant, which orders nothing.
  case valueOrdersNothing(sql: String, valueNumber: Int)
  /// `execute` was given a statement that returns rows, or `rows` or `row` one that returns none.
  case wrongCall(sql: String, returnsRows: Bool)
  case writeInRead(sql: String)
  /// `row`, `value` or `insert` found a second row.
  case severalRows(sql: String)
  /// `value` or `values` was given a statement whose rows have more than one column.
  case notOneColumn(sql: String, columns: [String])
  /// `insert`'s statement inserted no row.
  case nothingInserted(sql: String)
  /// `insert` was given a statement that does not begin with INSERT or REPLACE, or that has a RETURNING of its own.
  case notAnInsert(sql: String)
  /// A TEXT value of the result is not UTF-8: no String holds its bytes as they are.
  case notUTF8(column: String, sql: String)
  case noSuchColumn(column: String, sql: String, columns: [String])
  /// More than one column of the result has the name read.
  case ambiguousColumn(column: String, sql: String)
  /// The stored value does not fit the type read: NULL into a non-Optional, TEXT into an Int64, a REAL into an Int.
  case mismatch(column: String, sql: String, wanted: String, found: SQLiteValue)
  /// A Date outside the years a stored time is written for.
  case dateOutOfRange(Date, sql: String, valueNumber: Int)
  /// The transaction value was used after its body returned.
  case transactionEnded
  /// A call was made after `close()`.
  case closed
  /// SQLite rolled the transaction back by itself after an error the body caught (a full disk, an I/O error): its
  /// earlier statements are undone, and nothing more runs in it. `sql` is the statement that was not run; nil when the
  /// body returned and there was nothing left to commit.
  case rolledBack(sql: String?)
  /// `writeWithoutForeignKeys`'s body left rows referring to rows that are not there; nothing was committed. The
  /// first hundred are listed.
  case foreignKeyViolations([SQLiteForeignKeyViolation])
  /// The file could not be opened: SQLite's own answer (no folder, no permission, no database, a lock held for the whole
  /// wait), or the package's, with the step `openCheck` and its words in `message` (a path that names no
  /// file, a file this process may not write, a file that will not go into WAL).
  case cannotOpen(path: String, SQLiteFailure)

  /// - Complexity: O(n) in the columns or the violations the error holds.
  public var description: String {
    switch self {
    case .busy(let failure):
      failure.step == .beginWrite
        ? "the write could not start (\(failure.extendedCode)): \(failure.message); another connection, of this process or another, held this file's write lock for the whole wait of ten seconds: call again, or end that connection's transaction"
        : "SQLite is busy (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql)); another connection held the lock for the whole wait of ten seconds"
    case .constraint(let failure):
      failure.step == .commit
        ? "SQLite refused the commit of this write by a constraint (\(failure.extendedCode)): \(failure.message); a row is left referring to a row that is not there, and nothing was committed: insert the row referred to, or delete the row that refers, before the body returns"
        : "SQLite refused by a constraint (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql))"
    case .failed(let failure):
      "SQLite failed (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql))"
        + (failure.message.hasPrefix("near \":value")
          ? "; if a value stands there where SQLite takes no parameter, write a table's or column's name as \\(identifier:), an integer as \\(literal:)"
          : "")
        + (failure.message.hasSuffix("cannot use variables")
          || failure.message == "parameters are not allowed in views"
          ? "; the body of a trigger or a view takes no value: write an integer there as \\(literal:), any other in the SQL itself"
          : "")
        + (failure.message.hasPrefix("near \"SELECT\"") && failure.sql.contains(SQL.listOpening)
          ? "; if a list stands there, write it inside parentheses, as in IN (\\(ids))" : "")
        + (failure.message == "no such column: rowid" && failure.sql.hasSuffix(SQL.returningRowid)
          ? "; tx.insert returns a rowid, which a WITHOUT ROWID table has none of: end the INSERT with a RETURNING of its key and read it with tx.row"
          : "")
        + (failure.message.hasPrefix("cannot VACUUM") ? "; call db.vacuum() outside any write" : "")
        + (failure.code == 6
          ? "; this statement cannot run inside a transaction, which every body is" : "")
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
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) stands where ORDER BY or GROUP BY takes a column, and a value there is a constant that orders nothing: write a column's name as \\(identifier:), and a direction or an expression in the SQL itself"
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
      "\(quoted(sql)) inserted no row, so tx.insert has no id to return: where inserting none is expected (OR IGNORE, ON CONFLICT DO NOTHING, INSERT … SELECT), end the statement with RETURNING and read it with tx.row, which gives nil"
    case .notAnInsert(let sql):
      "tx.insert runs a statement that begins with INSERT or REPLACE and has no RETURNING of its own, which \(quoted(sql)) is not: run it with tx.execute, or with tx.row or tx.rows when it has a RETURNING"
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
        : "column \(quoted(column)) of \(quoted(sql)) holds \(found.shown), which does not read as \(wanted)\(wanted.hasPrefix("Date") ? " (TEXT YYYY-MM-DD HH:MM:SS.SSS, UTC)" : ""): read it as the type it holds, or convert it in the SQL"
    case .dateOutOfRange(let date, let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) is the Date \(date.timeIntervalSinceReferenceDate) s since 2001, outside years 1601 to 9999, the stored form's range: interpolate a Date inside them, or nil"
    case .closed:
      "the database was closed before this call: call close() after the last call, or open the file again with SQLiteDatabase(path:)"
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
    case .cannotOpen(let path, let failure):
      if failure.step == .openCheck {
        "cannot open \(quoted(path)): \(failure.message)"
      } else if failure.code == 5 {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.message); another connection holds its lock for longer than the wait of ten seconds: end the program that has the file open, or open again"
      } else {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.message); its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
      }
    }
  }
}

extension SQLiteError {
  /// What `localizedDescription` gives: the same words.
  public var errorDescription: String? { description }
}

private func quoted(_ text: String) -> String { "`\(text)`" }
