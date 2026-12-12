import Foundation

/// The column names of one statement's rows, and where each stands. A class, so that each row holds one reference to
/// its statement's column names and not a copy of them.
final class Columns: Sendable {
  fileprivate let sql: String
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

  fileprivate func position(of name: String) throws(SQLiteError) -> Int {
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

  /// The value of the column named `name` (exactly, as the SELECT names it), as the type the place it is read into
  /// asks for: one of the closed set, or an Optional of one for a column that may be NULL. Throws when no column or
  /// more than one has that name, or when the value does not fit the type (NULL into a non-Optional included). Read
  /// as `SQLiteValue`, a NULL is `.null`; as `SQLiteValue?`, nil.
  public subscript(_ name: String) -> Int64 { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> Int64? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> Int { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> Int? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> Double { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> Double? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> Bool { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> Bool? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> String { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> String? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> Data { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> Data? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> Date { get throws(SQLiteError) { try value(name) } }
  public subscript(_ name: String) -> Date? { get throws(SQLiteError) { try optional(name) } }
  public subscript(_ name: String) -> SQLiteValue { get throws(SQLiteError) { try value(name) } }

  // Kept though `SQLiteValue` has `.null`: without it `let v: SQLiteValue? = try row["x"]` still builds, through the
  // subscript above, and holds `.some(.null)` for a NULL, which no `== nil` finds. No unavailable overload refuses
  // that (the compiler prefers the promotion), so the Optional reads a NULL as nil, as every other type's does.
  public subscript(_ name: String) -> SQLiteValue? {
    get throws(SQLiteError) { try optional(name) }
  }

  /// Any other type: refused where it is written, with the fix.
  @available(
    *, unavailable,
    message:
      "a column is read as Int64, Int, Double, Bool, String, Data, Date or SQLiteValue (or an Optional of one): read it into one of them and convert (an enum's or an id's init(rawValue:))"
  )
  public subscript<T>(_ name: String) -> T { fatalError("unavailable") }

  private func value<T: SQLiteConvertible>(_ name: String) throws(SQLiteError) -> T {
    try value(at: try columns.position(of: name), named: name)
  }

  private func optional<T: SQLiteConvertible>(_ name: String) throws(SQLiteError) -> T? {
    try optional(at: try columns.position(of: name), named: name)
  }

  /// The value of a row with one column.
  func only<T: SQLiteConvertible>() throws(SQLiteError) -> T {
    try value(at: 0, named: columns.names[0])
  }

  func onlyOptional<T: SQLiteConvertible>() throws(SQLiteError) -> T? {
    try optional(at: 0, named: columns.names[0])
  }

  private func value<T: SQLiteConvertible>(at position: Int, named name: String)
    throws(SQLiteError) -> T
  {
    let value = values[position]
    guard let typed = T(sqliteValue: value) else {
      throw .mismatch(column: name, sql: columns.sql, wanted: T.sqliteTypeName, found: value)
    }
    return typed
  }

  private func optional<T: SQLiteConvertible>(at position: Int, named name: String)
    throws(SQLiteError) -> T?
  {
    let value = values[position]
    if value == .null { return nil }
    guard let typed = T(sqliteValue: value) else {
      throw .mismatch(column: name, sql: columns.sql, wanted: T.sqliteTypeName + "?", found: value)
    }
    return typed
  }
}
