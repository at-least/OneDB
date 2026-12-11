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
    /// The refusal's words: they hold the statement as it was prepared, a `?` where each value is interpolated.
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
/// the program's own migrator just made), running none of them.
///
/// A statement is the argument of a call that takes `SQL`: `execute`, `insert`, `rows` or `row` on a transaction (the
/// parameter of a `write` or `read` body, or a parameter typed `SQLiteReadTx` or `SQLiteWriteTx`), and any function
/// of these sources that declares a parameter of type `SQL`. The argument is a string literal, or the name of a
/// `let … : SQL = "…"` or of a function returning `SQL` from one literal. Each interpolated value is the parameter a
/// call makes of it; `\(identifier:)` of a string literal and `\(sql:)` of a named SQL value are written out. A
/// statement with a part known only when the program runs is listed in `unchecked`, with why. `SQL(trusted:)` is not
/// looked at, nor is a call on a transaction held some other way (a stored property).
public func checkSQLStatements(
  inSwiftSourcesUnder folders: [String], againstDatabaseAt path: String
) async throws -> SQLStatementReport {
  var trees: [(file: String, tree: SourceFileSyntax)] = []
  for file in try swiftFiles(under: folders) {
    trees.append((file, Parser.parse(source: try String(contentsOfFile: file, encoding: .utf8))))
  }
  let declared = Declarations(viewMode: .sourceAccurate)
  for (_, tree) in trees { declared.walk(tree) }
  var calls: [Call] = []
  for (file, tree) in trees {
    let collector = Calls(file: file, tree: tree, takers: declared.takers)
    collector.walk(tree)
    calls += collector.calls
  }

  var statements: [(call: Call, text: String, values: Int)] = []
  var unchecked: [SQLStatementReport.Unchecked] = []
  for call in calls {
    var values = 0
    switch written(call.sql, declared.parts, &values, depth: 0) {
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

/// A named SQL value of the sources: its literal, and the block it is local to (nil for one of a type or a file).
struct Part {
  let literal: StringLiteralExprSyntax
  let scope: SyntaxIdentifier?
}

/// Where the SQL of a call comes from.
enum Source {
  case literal(StringLiteralExprSyntax)
  /// A `SQL` constant or a function returning `SQL`, by its name, as read at `site`.
  case named(String, site: Syntax)
}

/// One call that takes `SQL`.
struct Call {
  let file: String
  let line: Int
  let column: Int
  /// What the call's name says its statement returns; nil for a function of the sources' own.
  let returnsRows: Bool?
  let sql: Source
}

/// The statement's text, or why it cannot be known from the sources.
enum Written {
  case text(String)
  case unknown(String)
}

/// The text SQLite is given for `source`: each interpolated value a `?` (counted in `values`), each known part in
/// place.
func written(_ source: Source, _ parts: [String: [Part]], _ values: inout Int, depth: Int)
  -> Written
{
  let literal: StringLiteralExprSyntax
  switch source {
  case .literal(let given): literal = given
  case .named(let name, let site):
    let named = parts[name] ?? []
    // a value of the block the name is read in, before one of a type or a file
    let local = named.filter { part in
      part.scope.map { scope in site.ancestors.contains { $0.id == scope } } ?? false
    }
    let found = local.isEmpty ? named.filter { $0.scope == nil } : local
    guard let first = found.first else {
      return .unknown(
        "`\(name)` is no `let \(name): SQL = \"…\"` nor a function returning SQL from one literal in these sources: its text is known only when the program runs"
      )
    }
    guard found.count == 1 else {
      return .unknown(
        "\(found.count) SQL values of these sources are named `\(name)`: give each its own name")
    }
    literal = first.literal
  }
  guard depth < 16 else { return .unknown("its parts name each other") }

  // the literal's own source with each interpolation replaced by a mark, parsed again as a plain literal: Swift's
  // parser then gives the text, whatever the literal's quotes, escapes and indentation
  var replacements: [String] = []
  var source = ""
  let start = literal.positionAfterSkippingLeadingTrivia.utf8Offset
  let whole = Array(literal.trimmedDescription.utf8)
  var copied = 0
  for segment in literal.segments {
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
      replacements.append("?")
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
      switch written(.named(name, site: Syntax(literal)), parts, &values, depth: depth + 1) {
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

/// The name an expression refers to: `name`, `Self.name`, `Type.name`, and each called.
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

extension SyntaxProtocol {
  /// The nodes this one is inside, nearest first.
  var ancestors: some Sequence<Syntax> {
    sequence(first: parent, next: { $0?.parent }).compactMap { $0 }
  }
}

/// The parameters of `function` typed `SQL`: the name each has inside the body, its label at a call, its position.
private func sqlParameters(_ parameters: FunctionParameterListSyntax)
  -> [(name: String, label: String?, index: Int)]
{
  parameters.enumerated().compactMap { index, parameter in
    guard parameter.type.trimmedDescription == "SQL" else { return nil }
    let first = parameter.firstName.text
    return ((parameter.secondName ?? parameter.firstName).text, first == "_" ? nil : first, index)
  }
}

/// What the sources declare: their named SQL values, and their functions that take `SQL`.
final class Declarations: SyntaxVisitor {
  private(set) var parts: [String: [Part]] = [:]
  /// By function name: where a call gives it `SQL`.
  private(set) var takers: [String: [(label: String?, index: Int)]] = [:]

  /// The block `node` is local to: a function's or a closure's; nil for a member of a type or a file's own.
  private func scope(of node: some SyntaxProtocol) -> SyntaxIdentifier? {
    for ancestor in node.ancestors {
      if ancestor.is(CodeBlockSyntax.self) || ancestor.is(ClosureExprSyntax.self) {
        return ancestor.id
      }
      if ancestor.is(MemberBlockSyntax.self) { return nil }
    }
    return nil
  }

  /// `let name: SQL = "…"`; a `var` may be another text by the time it is run
  override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
    guard node.bindingSpecifier.tokenKind == .keyword(.let) else { return .visitChildren }
    for binding in node.bindings {
      if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
        binding.typeAnnotation?.type.trimmedDescription == "SQL",
        let literal = binding.initializer?.value.as(StringLiteralExprSyntax.self)
      {
        parts[name, default: []].append(Part(literal: literal, scope: scope(of: node)))
      }
    }
    return .visitChildren
  }

  /// `func name(…) -> SQL { "…" }`, with or without `return`; and a function that takes `SQL`
  override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
    for parameter in sqlParameters(node.signature.parameterClause.parameters) {
      takers[node.name.text, default: []].append((parameter.label, parameter.index))
    }
    guard node.signature.returnClause?.type.trimmedDescription == "SQL",
      let only = node.body?.statements.first, node.body?.statements.count == 1
    else { return .visitChildren }
    let returned =
      only.item.as(ReturnStmtSyntax.self)?.expression ?? only.item.as(ExprSyntax.self)
    if let literal = returned?.as(StringLiteralExprSyntax.self) {
      parts[node.name.text, default: []].append(Part(literal: literal, scope: scope(of: node)))
    }
    return .visitChildren
  }
}

/// Collects one file's calls that take `SQL`.
final class Calls: SyntaxVisitor {
  private let file: String
  private let converter: SourceLocationConverter
  private let takers: [String: [(label: String?, index: Int)]]
  private(set) var calls: [Call] = []

  init(file: String, tree: SourceFileSyntax, takers: [String: [(label: String?, index: Int)]]) {
    self.file = file
    self.takers = takers
    converter = SourceLocationConverter(fileName: file, tree: tree)
    super.init(viewMode: .sourceAccurate)
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    guard let name = calledName(node.calledExpression) else { return .visitChildren }
    let arguments = Array(node.arguments)
    let onTransaction: Bool? = ["execute": false, "insert": false, "rows": true, "row": true][name]
    if let returnsRows = onTransaction, arguments.count == 1, arguments[0].label == nil,
      let receiver = node.calledExpression.as(MemberAccessExprSyntax.self)?.base,
      isTransaction(receiver, at: node)
    {
      add(arguments[0].expression, returnsRows: returnsRows, at: node)
    } else {
      for taker in takers[name] ?? []
      where taker.index < arguments.count && arguments[taker.index].label?.text == taker.label {
        add(arguments[taker.index].expression, returnsRows: onTransaction, at: node)
        break
      }
    }
    return .visitChildren
  }

  private func add(_ argument: ExprSyntax, returnsRows: Bool?, at node: FunctionCallExprSyntax) {
    let sql: Source
    if let literal = argument.as(StringLiteralExprSyntax.self) {
      sql = .literal(literal)
    } else if let name = calledName(argument), name != "SQL" {
      // the function's own SQL parameter handed on: its callers' arguments are the statements
      if argument.is(DeclReferenceExprSyntax.self), isOwnSQLParameter(name, at: node) { return }
      sql = .named(name, site: Syntax(node))
    } else {
      return
    }
    let location = argument.startLocation(converter: converter)
    calls.append(
      Call(
        file: file, line: location.line, column: location.column, returnsRows: returnsRows, sql: sql
      ))
  }

  /// `receiver` is a transaction, as far as syntax tells: the parameter of a closure given to `write` or `read`, or a
  /// parameter typed `SQLiteReadTx` or `SQLiteWriteTx`.
  private func isTransaction(_ receiver: ExprSyntax, at node: some SyntaxProtocol) -> Bool {
    guard let name = receiver.as(DeclReferenceExprSyntax.self)?.baseName.text else { return false }
    for ancestor in node.ancestors {
      if let closure = ancestor.as(ClosureExprSyntax.self) {
        var typed = false
        var named = false
        switch closure.signature?.parameterClause {
        case .simpleInput(let list): named = list.contains { $0.name.text == name }
        case .parameterClause(let clause):
          for parameter in clause.parameters
          where (parameter.secondName ?? parameter.firstName).text == name {
            named = true
            typed = isTransactionType(parameter.type)
          }
        case nil: named = name == "$0"
        }
        if named { return typed || isBodyOfWriteOrRead(closure) }
      } else if let function = ancestor.as(FunctionDeclSyntax.self) {
        for parameter in function.signature.parameterClause.parameters
        where (parameter.secondName ?? parameter.firstName).text == name {
          return isTransactionType(parameter.type)
        }
      }
    }
    return false
  }

  private func isTransactionType(_ type: TypeSyntax?) -> Bool {
    guard let type else { return false }
    return ["SQLiteReadTx", "SQLiteWriteTx"].contains(type.trimmedDescription)
  }

  private func isBodyOfWriteOrRead(_ closure: ClosureExprSyntax) -> Bool {
    for ancestor in closure.ancestors {
      if let call = ancestor.as(FunctionCallExprSyntax.self) {
        return ["write", "read"].contains(calledName(call.calledExpression) ?? "")
      }
      if ancestor.is(CodeBlockSyntax.self) || ancestor.is(ClosureExprSyntax.self) { return false }
    }
    return false
  }

  private func isOwnSQLParameter(_ name: String, at node: some SyntaxProtocol) -> Bool {
    for ancestor in node.ancestors {
      if let function = ancestor.as(FunctionDeclSyntax.self) {
        return sqlParameters(function.signature.parameterClause.parameters).contains {
          $0.name == name
        }
      }
    }
    return false
  }
}
