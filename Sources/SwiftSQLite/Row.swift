// A result row, read by column name into a typed value.
import Foundation

/// The column names of one statement's result, shared by its rows.
final class Columns: Sendable {
  let sql: String
  let names: [String]
  private let index: [String: Int]
  private let repeated: Set<String>

  init(sql: String, names: [String]) {
    self.sql = sql
    self.names = names
    var index: [String: Int] = [:]
    var repeated: Set<String> = []
    for (i, name) in names.enumerated() {
      if index[name] == nil { index[name] = i } else { repeated.insert(name) }
    }
    self.index = index
    self.repeated = repeated
  }

  func position(of name: String) throws(SQLiteError) -> Int {
    guard let position = index[name] else {
      throw .noSuchColumn(column: name, sql: sql, columns: names)
    }
    guard !repeated.contains(name) else { throw .ambiguousColumn(column: name, sql: sql) }
    return position
  }
}

/// One row of a result, its values copied out of SQLite: it outlives the statement and the transaction.
public struct SQLiteRow: Sendable {
  let columns: Columns
  let values: [SQLiteValue]

  /// The value of the column named `name` (exactly, as the SELECT names it) as `T`. Throws when no column or more
  /// than one has that name, or when the value does not fit `T` (NULL included: read it as `T?`).
  public subscript<T: SQLiteConvertible>(_ name: String) -> T {
    get throws(SQLiteError) {
      let value = values[try columns.position(of: name)]
      guard let typed = T(sqliteValue: value) else {
        throw .mismatch(column: name, sql: columns.sql, wanted: T.sqliteTypeName, found: value)
      }
      return typed
    }
  }

  /// The value of the column named `name` as `T`, nil for NULL. Throws as the non-Optional reading does otherwise.
  public subscript<T: SQLiteConvertible>(_ name: String) -> T? {
    get throws(SQLiteError) {
      let value = values[try columns.position(of: name)]
      if value == .null { return nil }
      guard let typed = T(sqliteValue: value) else {
        throw .mismatch(
          column: name, sql: columns.sql, wanted: T.sqliteTypeName + "?", found: value)
      }
      return typed
    }
  }
}
