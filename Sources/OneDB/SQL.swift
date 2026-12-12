import Foundation

/// The SQL of one call. Made only from a string literal: `"SELECT … WHERE \"id\" = \(id)"` binds `id` to a parameter. A
/// `String` is not accepted where a `SQL` is asked (the literal's own text is a `StaticString`, which no running
/// program can make), and an interpolated value of a type outside the closed set does not compile.
public struct SQL: Sendable, ExpressibleByStringInterpolation {
  /// The statement as SQLite is given it: `:value1`, `:value2`, … where each value was interpolated, in order. Named,
  /// so that a `?` written by hand takes a place of its own beside them and is seen.
  public let text: String
  let binds: [(any SQLiteConvertible)?]
  let pieces: [String]

  private init(pieces: [String], binds: [(any SQLiteConvertible)?]) {
    precondition(
      pieces.count == binds.count + 1, "a statement has one piece more than it has values")
    self.pieces = pieces
    self.binds = binds
    // numbered here, once the whole statement is known: a part brought in by \(sql:) has no numbers of its own
    var text = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() {
      // a digit, a letter (to SQLite every character past ASCII is one), `$`, `::` or `(` next would be read as
      // the rest of the name
      let joins = piece.unicodeScalars.first.map {
        $0 == "_" || $0 == "$" || $0 == ":" || $0 == "(" || !$0.isASCII
          || CharacterSet.alphanumerics.contains($0)
      }
      text += SQL.parameter(n + 1) + (joins == true ? " " : "") + piece
    }
    self.text = text
  }

  static let parameterPrefix = ":value"
  static func parameter(_ number: Int) -> String { "\(parameterPrefix)\(number)" }
  static let listOpening = "SELECT \"value\" FROM json_each("

  /// The number of the first value that is the whole first term of an ORDER BY, GROUP BY or PARTITION BY: bound, it
  /// is a constant, which orders nothing, and no column's name or number. A value that begins an expression there
  /// (`ORDER BY \(pinned) = "id" DESC`) is none; a later term is not looked at.
  static func orderingValueNumber(in pieces: [String]) -> Int? {
    pieces.indices.dropLast().first { i in
      let before = pieces[i].split(whereSeparator: \.isWhitespace).suffix(2).map { $0.uppercased() }
      guard before.count == 2, before[1] == "BY",
        ["ORDER", "GROUP", "PARTITION"].contains(where: before[0].hasSuffix)
      else { return false }
      let after = pieces[i + 1].drop(while: \.isWhitespace)
      guard let next = after.first else { return true }
      if next == "," || next == ")" || next == ";" { return true }
      let word = after.prefix { $0.isLetter }.uppercased()
      return ["ASC", "DESC", "COLLATE", "NULLS", "LIMIT"].contains(word)
    }.map { $0 + 1 }
  }

  static let returningRowid = "\nRETURNING rowid AS \"rowid\""

  enum ParameterFault: Equatable {
    case valueNotAParameter(valueNumber: Int)
    case handParameter
  }

  /// What is wrong with a statement's parameter `names`, or nil. SQLite numbers named parameters in the order they
  /// first stand: `names` equal to the values' names in their
  /// order holds no parameter written by hand.
  static func parameterFault(names: [String?], valueCount: Int) -> ParameterFault? {
    let wanted = (0..<valueCount).map { parameter($0 + 1) }
    if names == wanted { return nil }
    let found = Set(names.compactMap { $0 })
    if let missing = wanted.firstIndex(where: { !found.contains($0) }) {
      return .valueNotAParameter(valueNumber: missing + 1)
    }
    return .handParameter
  }

  public init(stringLiteral value: StaticString) {
    self.init(pieces: [value.description], binds: [])
  }

  public init(stringInterpolation: Interpolation) {
    self.init(pieces: stringInterpolation.pieces, binds: stringInterpolation.binds)
  }

  /// SQL the program built as a `String` (a schema's generated CREATE TABLE): run as it is, binding nothing. Whoever
  /// builds the string answers for every character of it; a value from outside the program never goes in.
  public init(trusted text: String) { self.init(pieces: [text], binds: []) }

  public struct Interpolation: StringInterpolationProtocol, Sendable {
    fileprivate var pieces = [""]
    fileprivate var binds: [(any SQLiteConvertible)?] = []

    public init(literalCapacity: Int, interpolationCount: Int) {
      pieces.reserveCapacity(interpolationCount + 1)
      binds.reserveCapacity(interpolationCount)
    }

    private mutating func write(_ text: String) { pieces[pieces.count - 1] += text }

    public mutating func appendLiteral(_ literal: StaticString) { write(literal.description) }

    /// A value: a parameter bound to it, NULL for nil. One overload for each type of the closed set, so no type of a
    /// caller's own can join it.
    public mutating func appendInterpolation(_ value: Int64) { bind(value) }
    public mutating func appendInterpolation(_ value: Int64?) { bind(value) }
    public mutating func appendInterpolation(_ value: Int) { bind(value) }
    public mutating func appendInterpolation(_ value: Int?) { bind(value) }
    public mutating func appendInterpolation(_ value: Double) { bind(value) }
    public mutating func appendInterpolation(_ value: Double?) { bind(value) }
    public mutating func appendInterpolation(_ value: Bool) { bind(value) }
    public mutating func appendInterpolation(_ value: Bool?) { bind(value) }
    public mutating func appendInterpolation(_ value: String) { bind(value) }
    public mutating func appendInterpolation(_ value: String?) { bind(value) }
    public mutating func appendInterpolation(_ value: Data) { bind(value) }
    public mutating func appendInterpolation(_ value: Data?) { bind(value) }
    public mutating func appendInterpolation(_ value: Date) { bind(value) }
    public mutating func appendInterpolation(_ value: Date?) { bind(value) }
    public mutating func appendInterpolation(_ value: SQLiteValue) { bind(value) }
    public mutating func appendInterpolation(_ value: SQLiteValue?) { bind(value) }

    private mutating func bind(_ value: (any SQLiteConvertible)?) {
      binds.append(value)
      pieces.append("")
    }

    /// Any other type: refused where it is written, with the fix (the compiler alone says only that it failed to
    /// produce a diagnostic).
    @available(
      *, unavailable,
      message:
        "a value interpolated into SQL is bound as Int64, Int, Double, Bool, String, Data, Date or SQLiteValue (or an Optional of one), or is a list [Int64], [Int] or [String]: convert this value to one of them (an enum's or an id's rawValue, Int64(x), String(x), a list of another element as ids.map(\\.rawValue) or ids.map(\\.uuidString)), or write \\(identifier:) for a name, \\(sql:) for a part of a statement, \\(literal:) for an integer where SQLite takes no parameter"
    )
    public mutating func appendInterpolation<T>(_ value: T) {}

    /// A list of integers, for `IN (\(ids))`: a subquery of its values, bound as one parameter whatever its length
    /// (none for an empty list, which no value is IN).
    /// Its values are compared as they are, with no conversion to the column's type as a written list gets: a list
    /// of integers finds nothing in a TEXT column holding their digits.
    public mutating func appendInterpolation(_ values: [Int64]) {
      appendList("[" + values.map { String($0) }.joined(separator: ",") + "]")
    }

    public mutating func appendInterpolation(_ values: [Int]) {
      appendList("[" + values.map { String($0) }.joined(separator: ",") + "]")
    }

    /// A list of strings, for `IN (\(names))`: as the list of integers.
    public mutating func appendInterpolation(_ values: [String]) {
      appendList("[" + values.map(jsonString).joined(separator: ",") + "]")
    }

    private mutating func appendList(_ json: String) {
      write(SQL.listOpening)
      bind(json)
      write(")")
    }

    /// A table's or column's name: written double-quoted, a `"` inside it doubled.
    public mutating func appendInterpolation(identifier: String) {
      write("\"" + identifier.replacing("\"", with: "\"\"") + "\"")
    }

    /// A part of a statement made elsewhere as `SQL` (a condition several statements share): its text here, its
    /// values bound in their place.
    public mutating func appendInterpolation(sql: SQL) {
      write(sql.pieces[0])
      pieces += sql.pieces.dropFirst()
      binds += sql.binds
    }

    /// A String is no part of a statement. Without this, swiftc says only that a String is no SQL, and
    /// `SQL(trusted:)` is the nearest thing that builds.
    @available(
      *, unavailable,
      message:
        "\\(sql:) takes a SQL value, not a String: declare the part as `let part: SQL = \"…\"`, each value written in it as \\(value), and write a table's or column's name as \\(identifier:)"
    )
    public mutating func appendInterpolation(sql: String) {}

    /// An integer where SQLite takes no parameter (`PRAGMA user_version = \(literal: 3)`, a DEFAULT in a CREATE
    /// TABLE): its digits, a negative one after a blank so that a minus before it does not begin a comment.
    public mutating func appendInterpolation(literal: Int64) {
      write(literal < 0 ? " \(literal)" : "\(literal)")
    }

    public mutating func appendInterpolation(literal: Int) {
      appendInterpolation(literal: Int64(literal))
    }
  }
}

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
