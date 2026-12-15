public import Foundation

/// A class, so that each row holds one reference to its statement's column names and not a copy.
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

/// Its values are copied out of SQLite: it outlives the statement and the transaction.
public struct SQLiteRow: Sendable {
  let columns: Columns
  let values: [SQLiteValue]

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

  // Without it `let v: SQLiteValue? = try row["x"]` builds through the one above and holds `.some(.null)`, which no
  // `== nil` finds; no unavailable overload can refuse that, the compiler preferring the promotion.
  public subscript(_ name: String) -> SQLiteValue? {
    get throws(SQLiteError) { try optional(name) }
  }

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

  func onlyValue<T: SQLiteConvertible>() throws(SQLiteError) -> T {
    try value(at: 0, named: columns.names[0])
  }

  func onlyOptionalValue<T: SQLiteConvertible>() throws(SQLiteError) -> T? {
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
