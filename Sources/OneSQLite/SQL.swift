public import Foundation

/// A statement, or a part of one that `\(sql:)` joins into another, its values kept apart from its text. Its literal's
/// pieces are `StaticString`s, which no running program can make: a text made at run time becomes SQL only through
/// `init(trusted:)`, or as a quoted name through `\(identifier:)`.
public struct SQL: Sendable, ExpressibleByStringInterpolation {
  /// Each value as `:value1`, `:value2`, …: named, so that a `?` written by hand takes a place of its own and is seen.
  public let text: String
  let binds: [(any SQLiteConvertible)?]
  let pieces: [String]

  init(pieces: [String], binds: [(any SQLiteConvertible)?]) {
    precondition(
      pieces.count == binds.count + 1, "a statement has one piece more than it has values")
    self.pieces = pieces
    self.binds = binds
    text = Self.text(of: pieces)
  }

  /// Numbered here, once the whole statement is known: a part brought in by \(sql:) has no numbers of its own.
  static func text(of pieces: [String]) -> String {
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
    return text
  }

  static let parameterPrefix = ":value"
  static func parameter(_ number: Int) -> String { "\(parameterPrefix)\(number)" }
  static let listOpening = "SELECT \"value\" FROM json_each("

  /// A value is a whole term in parentheses too, and a comment beside it is nothing.
  static func orderingValueNumber(in pieces: [String]) -> Int? {
    pieces.indices.dropLast().first { i in
      var opening = withoutComments(pieces[i])[...]
      var parentheses = 0
      while true {
        opening = opening.dropLast(opening.reversed().prefix(while: \.isWhitespace).count)
        guard opening.hasSuffix("(") else { break }
        parentheses += 1
        opening = opening.dropLast()
      }
      let before = opening.split(whereSeparator: \.isWhitespace).suffix(2).map { $0.uppercased() }
      guard before.count == 2, before[1] == "BY",
        ["ORDER", "GROUP", "PARTITION"].contains(where: before[0].hasSuffix)
      else { return false }
      var after = pastBlanksAndComments(Substring(pieces[i + 1]))
      for _ in 0..<parentheses {
        guard after.first == ")" else { return false }
        after = pastBlanksAndComments(after.dropFirst())
      }
      guard let next = after.first else { return true }
      if next == "," || next == ")" || next == ";" { return true }
      let word = after.prefix { $0.isLetter }.uppercased()
      return [
        "ASC", "DESC", "COLLATE", "NULLS", "LIMIT", "HAVING", "WINDOW", "ORDER", "ROWS", "RANGE",
        "GROUPS", "UNION",
        "EXCEPT", "INTERSECT",
      ].contains(word)
    }.map { $0 + 1 }
  }

  /// A piece begins outside quotes: a value never stands inside them.
  private static func withoutComments(_ piece: String) -> String {
    var out = ""
    var rest = piece[...]
    while let first = rest.first {
      if rest.hasPrefix("--") {
        rest = rest.drop { $0 != "\n" }
      } else if rest.hasPrefix("/*") {
        guard let end = rest.range(of: "*/") else { return out }
        rest = rest[end.upperBound...]
        out += " "
      } else if let closing = ["'": "'", "\"": "\"", "`": "`", "[": "]"][first] {
        let inside = rest.dropFirst()
        let end = inside.firstIndex(of: Character(closing)) ?? inside.endIndex
        out += rest[..<end] + closing
        rest = end == inside.endIndex ? "" : inside[inside.index(after: end)...]
      } else {
        out.append(first)
        rest = rest.dropFirst()
      }
    }
    return out
  }

  private static func pastBlanksAndComments(_ text: Substring) -> Substring {
    var rest = text.drop(while: \.isWhitespace)
    while true {
      if rest.hasPrefix("--") {
        rest = rest.drop { $0 != "\n" }
      } else if rest.hasPrefix("/*") {
        guard let end = rest.range(of: "*/") else { return "" }
        rest = rest[end.upperBound...]
      } else {
        return rest
      }
      rest = rest.drop(while: \.isWhitespace)
    }
  }

  enum ParameterFault: Equatable {
    case valueNotAParameter(valueNumber: Int)
    case handParameter
  }

  /// SQLite numbers named parameters in the order they first stand.
  static func parameterFault(names: [String?], valueCount: Int) -> ParameterFault? {
    let wanted = (0..<valueCount).map { parameter($0 + 1) }
    if names == wanted { return nil }
    let found = Set(names.compactMap { $0 })
    if let missing = wanted.firstIndex(where: { !found.contains($0) }) {
      return .valueNotAParameter(valueNumber: missing + 1)
    }
    return .handParameter
  }

  static let highestParameterNumber = 32766

  static func valuesApart(in pieces: [String]) -> (text: String, asParameters: Bool)? {
    let valueCount = pieces.count - 1
    guard valueCount > 0 else { return nil }
    let asParameters = valueCount * 2 <= highestParameterNumber
    var text = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() {
      text += (asParameters ? " ?\(valueCount + n + 1) " : " NULL ") + piece
    }
    return (text, asParameters)
  }

  static func writesAValuesParameterByHand(
    valueCount: Int, names: [String?], namesApart: [String?]?, apartAsParameters: Bool
  ) -> Bool {
    let own = (0..<valueCount).map { parameter($0 + 1) }
    guard let namesApart else {
      // SQLite refused the text apart: a value is part of a quoted name. With every value's parameter there all the
      // same, one was written by hand; with one missing, the bind names it
      let found = Set(names.compactMap { $0 })
      return names.count == valueCount && own.allSatisfy(found.contains)
    }
    guard apartAsParameters else { return !namesApart.isEmpty }
    // apart, a value's own number or name is there only written by hand
    return namesApart.prefix(valueCount).contains { $0 != nil }
      || !Set(namesApart.compactMap { $0 }).isDisjoint(with: own)
  }

  public init(stringLiteral value: StaticString) {
    self.init(pieces: [value.description], binds: [])
  }

  public init(stringInterpolation: Interpolation) {
    self.init(pieces: stringInterpolation.pieces, binds: stringInterpolation.binds)
  }

  /// A value from outside the program never goes into `text`: nothing here can tell it from SQL.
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

    /// One overload for each type of the closed set, so no type of a caller's own can join it.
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

    @available(
      *, unavailable,
      message:
        "a value interpolated into SQL is bound as Int64, Int, Double, Bool, String, Data, Date or SQLiteValue (or an Optional of one), or is a list [Int64], [Int] or [String]: convert this value to one of them (an enum's or an id's rawValue, Int64(x), String(x), a list of another element as ids.map(\\.rawValue) or ids.map(\\.uuidString)), or write \\(identifier:) for a name, \\(sql:) for a part of a statement, \\(literal:) for an integer where SQLite takes no parameter"
    )
    public mutating func appendInterpolation<T>(_ value: T) {}

    /// Written `IN (\(ids))`: one parameter whatever its length. Its values are compared as they are,
    /// without the column's type a written list gets: integers find nothing in a TEXT column holding their digits.
    public mutating func appendInterpolation(_ values: [Int64]) {
      appendList("[" + values.map { String($0) }.joined(separator: ",") + "]")
    }

    public mutating func appendInterpolation(_ values: [Int]) {
      appendList("[" + values.map { String($0) }.joined(separator: ",") + "]")
    }

    public mutating func appendInterpolation(_ values: [String]) {
      appendList("[" + values.map(jsonString).joined(separator: ",") + "]")
    }

    private mutating func appendList(_ json: String) {
      write(SQL.listOpening)
      bind(json)
      write(")")
    }

    public mutating func appendInterpolation(identifier: String) {
      write("\"" + identifier.replacing("\"", with: "\"\"") + "\"")
    }

    public mutating func appendInterpolation(sql: SQL) {
      write(sql.pieces[0])
      pieces += sql.pieces.dropFirst()
      binds += sql.binds
    }

    @available(
      *, unavailable,
      message:
        "\\(sql:) takes a SQL value, not a String: declare the part as `let part: SQL = \"…\"`, each value written in it as \\(value), and write a table's or column's name as \\(identifier:)"
    )
    public mutating func appendInterpolation(sql: String) {}

    /// A negative one after a blank, so that a minus before it does not begin a comment.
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
