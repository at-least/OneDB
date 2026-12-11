// Every SQL literal of a program's sources, prepared by SQLite against the program's schema without running it: what
// a test of the program calls once, so a statement no test reaches is still refused by the gate for a syntax error, a
// table or column the schema lacks, or the wrong call for what it returns.
import Foundation
import SwiftParser
import SwiftSQLite
import SwiftSyntax

/// What the check found in the sources.
public struct SQLStatementReport: Sendable, CustomStringConvertible {
  /// A statement SQLite, or this package, refuses.
  public struct Finding: Hashable, Sendable, CustomStringConvertible {
    public let file: String
    public let line: Int
    public let column: Int
    /// The refusal's words: they hold the statement as it was prepared, each interpolated value written NULL.
    public let message: String

    public var description: String { "\(file):\(line):\(column): \(message)" }
  }

  /// A statement the check could not prepare from its text: a part of it is known only when the program runs.
  public struct Unchecked: Hashable, Sendable, CustomStringConvertible {
    public let file: String
    public let line: Int
    public let column: Int
    public let reason: String

    public var description: String { "\(file):\(line):\(column): not checked: \(reason)" }
  }

  /// The statements prepared.
  public let checked: Int
  public let findings: [Finding]
  public let unchecked: [Unchecked]

  public var description: String {
    (["\(checked) statements prepared, \(findings.count) refused, \(unchecked.count) not checked"]
      + findings.map(\.description) + unchecked.map(\.description)).joined(separator: "\n")
  }
}

/// The Swift files under each of `folders`, in name order. Apart from the caller, which is asynchronous: on Apple's
/// SDKs the directory walker may not be made from an async context.
private func swiftFiles(under folders: [String]) throws -> [String] {
  var files: [String] = []
  for folder in folders {
    guard let walker = FileManager.default.enumerator(atPath: folder) else {
      throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: folder])
    }
    for case let name as String in walker where name.hasSuffix(".swift") {
      files.append(folder + "/" + name)
    }
  }
  return files.sorted()
}

/// Prepares every SQL statement written in the Swift files under `folders` against the database file at `path` (a file
/// the program's own migrator just made), running none of them. A statement is a string literal given to `execute`,
/// `insert`, `rows` or `row`, or a `SQL` constant or a function returning `SQL` given to one of them by name. Each
/// interpolated value is prepared as NULL; `\(identifier:)` of a string literal and `\(sql:)` of a `SQL` constant or
/// function of these sources are written out; a statement with any other `\(identifier:)` or `\(sql:)` is listed in
/// `unchecked`, with why. `SQL(trusted:)` is not looked at.
public func checkSQLStatements(
  inSwiftSourcesUnder folders: [String], againstDatabaseAt path: String
)
  async throws -> SQLStatementReport
{
  var parts: [String: [Literal]] = [:]
  var calls: [Call] = []
  for file in try swiftFiles(under: folders) {
    let tree = Parser.parse(source: try String(contentsOfFile: file, encoding: .utf8))
    let collector = Collector(file: file, tree: tree)
    collector.walk(tree)
    calls += collector.calls
    parts.merge(collector.parts) { $0 + $1 }
  }

  var statements: [(call: Call, text: String, values: Int)] = []
  var unchecked: [SQLStatementReport.Unchecked] = []
  for call in calls {
    var values = 0
    switch written(call.sql, parts, &values, depth: 0) {
    case .text(let text): statements.append((call, text, values))
    case .unknown(let reason):
      unchecked.append(
        .init(file: call.file, line: call.line, column: call.column, reason: reason))
    }
  }

  let prepared = statements.map {
    (text: $0.text, returnsRows: $0.call.returnsRows, values: $0.values)
  }
  let refusals: [String?] = try await SQLiteDatabase(path: path).write { tx in
    prepared.map { statement in
      do throws(SQLiteError) {
        try tx.prepareOnly(
          statement.text, returnsRows: statement.returnsRows, interpolatedValues: statement.values)
        return nil
      } catch {
        // a CREATE of what the migrated schema already holds parsed, and names what is there
        if case .failed(let failure) = error, failure.message.hasSuffix(" already exists") {
          return nil
        }
        return "\(error)"
      }
    }
  }
  let findings = zip(statements, refusals).compactMap { statement, refusal in
    refusal.map {
      SQLStatementReport.Finding(
        file: statement.call.file, line: statement.call.line, column: statement.call.column,
        message: $0)
    }
  }
  return SQLStatementReport(checked: statements.count, findings: findings, unchecked: unchecked)
}

/// A string literal that is SQL, as the source wrote it.
struct Literal {
  let node: StringLiteralExprSyntax
}

/// Where the SQL of a call comes from.
enum Source {
  case literal(Literal)
  /// A `SQL` constant or a function returning `SQL`, by its name.
  case named(String)
}

/// One call of `execute`, `insert`, `rows` or `row`.
struct Call {
  let file: String
  let line: Int
  let column: Int
  let returnsRows: Bool
  let sql: Source
}

/// The statement's text, or why it cannot be known from the sources.
enum Written {
  case text(String)
  case unknown(String)
}

/// The text SQLite is given for `source`: each interpolated value NULL (counted in `values`), each known part in place.
func written(_ source: Source, _ parts: [String: [Literal]], _ values: inout Int, depth: Int)
  -> Written
{
  let literal: Literal
  switch source {
  case .literal(let given): literal = given
  case .named(let name):
    guard let named = parts[name] else {
      return .unknown(
        "`\(name)` is no `let \(name): SQL = \"…\"` nor a function returning SQL from one literal in these sources"
      )
    }
    guard named.count == 1 else {
      return .unknown("\(named.count) SQL values of these sources are named `\(name)`")
    }
    literal = named[0]
  }
  guard depth < 16 else { return .unknown("its parts name each other") }

  // the literal's own source with each interpolation replaced by a mark, parsed again as a plain literal: Swift's
  // parser then gives the text, whatever the literal's quotes, escapes and indentation
  var replacements: [String] = []
  var source = ""
  let start = literal.node.positionAfterSkippingLeadingTrivia.utf8Offset
  let whole = Array(literal.node.trimmedDescription.utf8)
  var copied = 0
  for segment in literal.node.segments {
    guard case .expressionSegment(let interpolation) = segment else { continue }
    let from = interpolation.positionAfterSkippingLeadingTrivia.utf8Offset - start
    let to = interpolation.endPositionBeforeTrailingTrivia.utf8Offset - start
    source += String(decoding: whole[copied..<from], as: UTF8.self)
    source += mark(replacements.count)
    copied = to
    guard let argument = interpolation.expressions.first, interpolation.expressions.count == 1
    else { return .unknown("an interpolation with other than one argument") }
    switch argument.label?.text {
    case nil:
      values += 1
      replacements.append("NULL")
    case "literal": replacements.append("0")
    case "identifier":
      guard let name = argument.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue
      else {
        return .unknown(
          "`\(interpolation.trimmedDescription)` names a table or column known only when the program runs"
        )
      }
      replacements.append("\"" + name.replacing("\"", with: "\"\"") + "\"")
    case "sql":
      guard let name = calledName(argument.expression) else {
        return .unknown(
          "`\(interpolation.trimmedDescription)` is a part known only when the program runs")
      }
      switch written(.named(name), parts, &values, depth: depth + 1) {
      case .text(let text): replacements.append(text)
      case .unknown(let reason): return .unknown(reason)
      }
    case let label?: return .unknown("an interpolation labelled `\(label):`")
    }
  }
  source += String(decoding: whole[copied...], as: UTF8.self)
  var parser = Parser(source)
  guard
    var text = ExprSyntax.parse(from: &parser).as(StringLiteralExprSyntax.self)?
      .representedLiteralValue
  else { return .unknown("a string literal this check could not read") }
  for (index, replacement) in replacements.enumerated() {
    text = text.replacing(mark(index), with: replacement)
  }
  return .text(text)
}

/// What stands for the interpolation `index` while the literal is read: plain text no SQL holds.
private func mark(_ index: Int) -> String { "⟦swift-sqlite-check \(index)⟧" }

/// The name a `\(sql:)` argument or a call's argument refers to: `name`, `Self.name`, `Type.name`, and each called.
func calledName(_ expression: ExprSyntax) -> String? {
  if let reference = expression.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
  if let member = expression.as(MemberAccessExprSyntax.self) {
    return member.declName.baseName.text
  }
  if let call = expression.as(FunctionCallExprSyntax.self) {
    return calledName(call.calledExpression)
  }
  return nil
}

/// Collects one file's calls and its named SQL values.
final class Collector: SyntaxVisitor {
  private let file: String
  private let converter: SourceLocationConverter
  private(set) var calls: [Call] = []
  private(set) var parts: [String: [Literal]] = [:]

  init(file: String, tree: SourceFileSyntax) {
    self.file = file
    converter = SourceLocationConverter(fileName: file, tree: tree)
    super.init(viewMode: .sourceAccurate)
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    guard let member = node.calledExpression.as(MemberAccessExprSyntax.self),
      let returnsRows = ["execute": false, "insert": false, "rows": true, "row": true][
        member.declName.baseName.text],
      let argument = node.arguments.first, node.arguments.count == 1, argument.label == nil
    else { return .visitChildren }
    let sql: Source
    if let literal = argument.expression.as(StringLiteralExprSyntax.self) {
      sql = .literal(Literal(node: literal))
    } else if let name = calledName(argument.expression), name != "SQL" {
      sql = .named(name)
    } else {
      return .visitChildren
    }
    let location = argument.expression.startLocation(converter: converter)
    calls.append(
      Call(
        file: file, line: location.line, column: location.column, returnsRows: returnsRows, sql: sql
      ))
    return .visitChildren
  }

  /// `let name: SQL = "…"`
  override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
    if let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
      node.typeAnnotation?.type.trimmedDescription == "SQL",
      let literal = node.initializer?.value.as(StringLiteralExprSyntax.self)
    {
      parts[name, default: []].append(Literal(node: literal))
    }
    return .visitChildren
  }

  /// `func name(…) -> SQL { "…" }`, with or without `return`
  override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
    guard node.signature.returnClause?.type.trimmedDescription == "SQL",
      let only = node.body?.statements.first, node.body?.statements.count == 1
    else { return .visitChildren }
    let returned =
      only.item.as(ReturnStmtSyntax.self)?.expression ?? only.item.as(ExprSyntax.self)
    if let literal = returned?.as(StringLiteralExprSyntax.self) {
      parts[node.name.text, default: []].append(Literal(node: literal))
    }
    return .visitChildren
  }
}
