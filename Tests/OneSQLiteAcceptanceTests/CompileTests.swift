import Foundation
import TestSupport
import Testing

// iOS has no Process to run swiftc.
#if !os(iOS)
  struct Compiled {
    let exit: Int32
    let diagnostics: String
  }
#endif

/// The folder the build puts its products in: the first that holds OneSQLite.swiftmodule of the test runner's path, the test
/// bundle's path and the two folders above each. The bundle is a start too: on macOS the runner is the xctest host, in
/// the toolchain.
func productsFolder() throws -> URL {
  let fileManager = FileManager.default
  let starts = [Bundle.main.executableURL, Bundle(for: Anchor.self).bundleURL].compactMap { $0 }
  for start in starts {
    var folder = start
    for _ in 0..<3 {
      if fileManager.fileExists(atPath: folder.appending(path: "OneSQLite.swiftmodule").path) {
        return folder
      }
      folder.deleteLastPathComponent()
    }
  }
  throw TestSupportFailure(
    "productsFolder() found no OneSQLite.swiftmodule at \(starts.map(\.path)) or in the two folders above each, wanted it beside the built tests: "
      + "run swift build --build-tests; where it is built, correct the folders productsFolder() in CompileTests.swift looks in"
  )
}

private final class Anchor {}

#if !os(iOS)
  func compile(_ body: String, in folder: URL) throws -> Compiled {
    let source = """
      import OneSQLite

      func plant(_ db: SQLiteDatabase) async throws {
      \(body)
      }
      """
    let file = folder.appending(path: "plant-\(UUID().uuidString).swift")
    try Data(source.utf8).write(to: file)
    let log = folder.appending(path: "diagnostics-\(UUID().uuidString)")
    try Data().write(to: log)
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = [
      "swiftc", "-emit-sil", "-o", "/dev/null", "-swift-version", "6", "-I",
      try productsFolder().path,
      "-Xcc",
      "-fmodule-map-file=\(packageRoot.appending(path: "Sources/CSQLite/include/module.modulemap").path)",
      file.path,
    ]
    process.standardOutput = try FileHandle(forWritingTo: log)
    process.standardError = try FileHandle(forWritingTo: log)
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    // longer than `patience`: a compiler for each plant starts side by side
    let limit = DispatchTimeInterval.seconds(180)
    guard exited.wait(timeout: .now() + limit) == .success else {
      process.terminate()
      throw NeverHappened("the end of swiftc on the source\n\(source)\n", waited: limit)
    }
    return Compiled(
      exit: process.terminationStatus, diagnostics: try String(contentsOf: log, encoding: .utf8))
  }

  @Suite struct CompileTests {
    static let plants: [(name: String, body: String, refusal: String)] = [
      (
        "an open that does not say what it expects at the path",
        "_ = try SQLiteDatabase(path: \"app.db\")",
        "missing argument for parameter 'file' in call"
      ),
      (
        "an await in a write",
        "_ = try await db.write { tx in await Task.yield(); try tx.execute(\"DELETE FROM t\"); return 1 }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "a write inside a write",
        "_ = try await db.write { tx in try await db.write { inner in try inner.execute(\"DELETE FROM t\") } }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "a read inside a write",
        "_ = try await db.write { tx in try await db.read { r in try r.rows(\"SELECT 1 AS x\") } }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "an await in a read",
        "_ = try await db.read { tx in await Task.yield(); return try tx.rows(\"SELECT 1 AS x\").count }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "an await in a read with a limit",
        "_ = try await db.read(within: .seconds(1)) { tx in await Task.yield(); return try tx.rows(\"SELECT 1 AS x\").count }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "the transaction captured by a Task",
        "_ = try await db.write { tx in Task { try tx.execute(\"DELETE FROM t\") }; return 1 }",
        "risks causing data races"
      ),
      (
        "the transaction captured by a detached Task",
        "_ = try await db.read { tx in Task.detached { _ = try tx.rows(\"SELECT 1 AS x\") }; return 1 }",
        "risks causing data races"
      ),
      (
        "the transaction kept in a variable outside",
        "var kept: SQLiteWriteTx?\n_ = try await db.write { tx in kept = tx }\n_ = kept",
        "mutation of captured var 'kept' in concurrently-executing code"
      ),
      (
        "the transaction returned",
        "let tx = try await db.write { tx in tx }\n_ = tx",
        "Sendable"
      ),
      (
        "a String given as SQL",
        "let sql = \"DELETE FROM t\" + String(1)\n_ = try await db.write { tx in try tx.execute(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to rows",
        "let sql = \"SELECT 1 AS x\" + String(1)\n_ = try await db.read { tx in try tx.rows(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to row",
        "let sql = \"SELECT 1 AS x\" + String(1)\n_ = try await db.read { tx in try tx.row(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "an await in a write without foreign keys",
        "_ = try await db.writeWithoutForeignKeys { tx in await Task.yield(); return 1 }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "a value outside the closed set interpolated",
        """
        enum Kind: String { case a }
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS x WHERE 'a' = \\(Kind.a)") }
        """,
        "convert this value to one of them (an enum's or an id's rawValue"
      ),
      (
        "a String given as a part of a statement",
        """
        let part = "x = " + String(1)
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS x WHERE \\(sql: part)") }
        """,
        "\\(sql:) takes a SQL value, not a String: declare the part as `let part: SQL"
      ),
      (
        "an insert in a read",
        "_ = try await db.read { tx in try tx.insert(\"INSERT INTO t (x) VALUES (1)\") }",
        "'SQLiteReadTx' has no member 'insert'"
      ),
      (
        "an execute in a read",
        "_ = try await db.read { tx in try tx.execute(\"DELETE FROM t\") }",
        "'SQLiteReadTx' has no member 'execute'"
      ),
      (
        "a column read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lane: Lane = try tx.rows("SELECT 'draft' AS lane")[0]["lane"]
          return lane == .draft
        }
        """,
        "read it into one of them and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "a String given to insert",
        "let sql = \"INSERT INTO t (x) VALUES (\" + String(1) + \")\"\n_ = try await db.write { tx in try tx.insert(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to value",
        "let sql = \"SELECT \" + String(1)\n_ = try await db.read { tx in let n: Int64? = try tx.value(sql); return n }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to prepare",
        "let sql = \"SELECT \" + String(1)\n_ = try await db.read { tx in try tx.prepare(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a value read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lane: Lane? = try tx.value("SELECT 'draft' AS lane")
          return lane == .draft
        }
        """,
        "read it into an Optional of one of them and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "values read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lanes: [Lane] = try tx.values("SELECT 'draft' AS lane")
          return lanes.count
        }
        """,
        "read them into one of those and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "a String made SQL through the literal's initializer",
        """
        let built = "DELETE FROM t WHERE x = " + String(1)
        _ = SQL(stringLiteral: built)
        """,
        "cannot convert value of type 'String' to expected argument type 'StaticString'"
      ),
    ]

    @Test func theSameCommandBuildsWhatIsWrittenRight() async throws {
      try await withScratch { folder in
        let control = try compile(
          """
          _ = try await db.write { tx in try tx.execute("DELETE FROM t"); return 1 }
          _ = try await db.read { tx in try tx.rows("SELECT 1 AS x").count }
          _ = try await db.read(within: .seconds(1)) { tx in try tx.rows("SELECT 1 AS x").count }
          let kept: SQL = "SELECT 1 AS x"
          let value: SQLiteValue = try await db.read { tx in try tx.rows(kept)[0]["x"] }
          _ = try await db.writeWithoutForeignKeys { tx in try tx.row("SELECT \\(value) AS x") }
          let ids: [Int64] = try await db.write { tx in
            let id = try tx.insert("INSERT INTO t (x) VALUES (1)")
            try tx.prepare("SELECT x FROM t WHERE x = \\(id)")
            let n: Int? = try tx.value("SELECT count(*) FROM t")
            let found: [Int64?] = try tx.values("SELECT x FROM t LIMIT \\(literal: n ?? 0)")
            return found.compactMap { $0 }
          }
          _ = ids
          let part: SQL = "x = \\(1)"
          let version = 3
          _ = try await db.read { tx in try tx.rows("SELECT 1 AS x WHERE \\(sql: part) LIMIT \\(literal: version)") }
          """, in: folder)
        #expect(control.exit == 0, "the control did not build: \(control.diagnostics)")
      }
    }

    @Test(arguments: plants.map(\.name)) func aPlantedMistakeDoesNotBuild(_ name: String)
      async throws
    {
      let plant = try #require(Self.plants.first { $0.name == name })
      try await withScratch { folder in
        let planted = try compile(plant.body, in: folder)
        #expect(
          planted.exit != 0,
          "swiftc built the plant \"\(name)\", want it refused with: \(plant.refusal)")
        #expect(
          planted.diagnostics.contains(plant.refusal),
          "swiftc's words for the plant \"\(name)\" do not hold what is wanted, \(plant.refusal): \(planted.diagnostics)"
        )
      }
    }
  }
#endif
