// One statement's text and the values it binds, written as one string literal: a value interpolated into the literal
// becomes a parameter, never text, so no value can change what the statement is.

/// The SQL of one call. Made only from a string literal: `"SELECT … WHERE \"id\" = \(id)"` binds `id` to a `?`. A
/// `String` is not accepted where a `SQL` is asked, and an interpolated value of a type outside the closed set
/// (`SQLiteConvertible`) does not compile: interpolate its `rawValue`.
public struct SQL: Sendable, ExpressibleByStringInterpolation {
  /// The statement as SQLite is given it, a `?` where each value was interpolated.
  public let text: String
  let binds: [(any SQLiteConvertible)?]

  public init(stringLiteral value: String) {
    text = value
    binds = []
  }

  public init(stringInterpolation: Interpolation) {
    text = stringInterpolation.text
    binds = stringInterpolation.binds
  }

  /// SQL the program built as a `String` (a schema's generated CREATE TABLE): run as it is, binding nothing. Whoever
  /// builds the string answers for every character of it; a value from outside the program never goes in.
  public init(trusted text: String) {
    self.text = text
    binds = []
  }

  public struct Interpolation: StringInterpolationProtocol, Sendable {
    var text = ""
    var binds: [(any SQLiteConvertible)?] = []

    public init(literalCapacity: Int, interpolationCount: Int) {
      text.reserveCapacity(literalCapacity + interpolationCount)
      binds.reserveCapacity(interpolationCount)
    }

    public mutating func appendLiteral(_ literal: String) { text += literal }

    /// A value: a parameter bound to it.
    public mutating func appendInterpolation<T: SQLiteConvertible>(_ value: T) {
      text += "?"
      binds.append(value)
    }

    /// An optional value: a parameter bound to it, NULL for nil.
    public mutating func appendInterpolation<T: SQLiteConvertible>(_ value: T?) {
      text += "?"
      binds.append(value)
    }

    /// Any other type: refused where it is written, with the fix (the compiler alone says only that it failed to
    /// produce a diagnostic).
    @available(
      *, unavailable,
      message:
        "a value interpolated into SQL is bound as Int64, Int, Double, Bool, String, Data, Date or SQLiteValue (or an Optional of one), or is a list [Int64] or [String]: interpolate this value's rawValue, or \\(identifier:) for a name, \\(sql:) for a part of a statement, \\(literal:) for an integer where SQLite takes no parameter"
    )
    public mutating func appendInterpolation<T>(_ value: T) {}

    /// A list of integers, for `IN (\(ids))`: a subquery of its values, bound as one parameter whatever its length
    /// (none for an empty list, which no value is IN).
    public mutating func appendInterpolation(_ values: [Int64]) {
      text += "SELECT \"value\" FROM json_each(?)"
      binds.append("[" + values.map(String.init).joined(separator: ",") + "]")
    }

    /// A list of strings, for `IN (\(names))`: as the list of integers.
    public mutating func appendInterpolation(_ values: [String]) {
      text += "SELECT \"value\" FROM json_each(?)"
      binds.append("[" + values.map(jsonString).joined(separator: ",") + "]")
    }

    /// A table's or column's name: written double-quoted, a `"` inside it doubled.
    public mutating func appendInterpolation(identifier: String) {
      text += "\"" + identifier.replacing("\"", with: "\"\"") + "\""
    }

    /// A part of a statement made elsewhere as `SQL` (a condition several statements share): its text here, its
    /// values bound in their place.
    public mutating func appendInterpolation(sql: SQL) {
      text += sql.text
      binds += sql.binds
    }

    /// An integer where SQLite takes no parameter (`PRAGMA user_version = \(literal: 3)`, a DEFAULT in a CREATE
    /// TABLE): its digits.
    public mutating func appendInterpolation(literal: Int64) { text += String(literal) }
  }
}

/// `value` as a JSON string.
private func jsonString(_ value: String) -> String {
  var out = "\""
  for scalar in value.unicodeScalars {
    switch scalar {
    case "\"": out += "\\\""
    case "\\": out += "\\\\"
    case _ where scalar.value < 0x20:
      let hex = String(scalar.value, radix: 16)
      out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    default: out.unicodeScalars.append(scalar)
    }
  }
  return out + "\""
}
