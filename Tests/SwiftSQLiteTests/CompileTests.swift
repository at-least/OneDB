// What the compiler refuses: an await inside a body (so no write or read nested in a write), and the transaction
// value leaving its body. Each planted file is compiled as a user of the built module would, to SIL, where Swift's
// region isolation runs (a typecheck alone would pass the escapes), beside a control the same command builds.
import Foundation
import Testing

// The plants are compiled by a process this test starts (swiftc): iOS has no Process, so none of this is built there.
#if !os(iOS)
  /// What swiftc said of one planted file.
  struct Compiled {
    let exit: Int32
    let diagnostics: String
  }
#endif

/// The folder SwiftPM built into, holding SwiftSQLite.swiftmodule and SQLiteCrashChild: at or above the test runner, or at
/// or above the test bundle (on macOS the runner is the xctest host, which lives in the toolchain).
func productsFolder() throws -> URL {
  let fileManager = FileManager.default
  let starts = [Bundle.main.executableURL, Bundle(for: Anchor.self).bundleURL].compactMap { $0 }
  for start in starts {
    var folder = start
    for _ in 0..<3 {
      if fileManager.fileExists(atPath: folder.appending(path: "SwiftSQLite.swiftmodule").path) {
        return folder
      }
      folder.deleteLastPathComponent()
    }
  }
  throw CocoaError(
    .fileNoSuchFile,
    userInfo: [
      NSFilePathErrorKey: "SwiftSQLite.swiftmodule at or above the test runner or the test bundle"
    ])
}

private final class Anchor {}

#if !os(iOS)
  /// Compiles `body` (the statements of an async function given `db: SQLiteDatabase`) to SIL against the built module.
  func compile(_ body: String, in folder: URL) throws -> Compiled {
    let source = """
      import SwiftSQLite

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
      "-fmodule-map-file=\(packageRoot.appending(path: "Sources/CSwiftSQLite/include/module.modulemap").path)",
      file.path,
    ]
    process.standardOutput = try FileHandle(forWritingTo: log)
    process.standardError = try FileHandle(forWritingTo: log)
    try process.run()
    process.waitUntilExit()
    return Compiled(
      exit: process.terminationStatus, diagnostics: try String(contentsOf: log, encoding: .utf8))
  }

  @Suite struct CompileTests {
    /// Each plant with the words the refusal must hold; the control is every plant's body without its fault.
    static let plants: [(name: String, body: String, refusal: String)] = [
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
        "an Optional SQLiteValue interpolated",
        "let v: SQLiteValue? = nil\n_ = try await db.read { tx in try tx.rows(\"SELECT \\(v) AS x\") }",
        "SQLiteValue (whose .null is a NULL)"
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
        "an insert asked for its rowid",
        """
        _ = try await db.write { tx in
          if try tx.rows("SELECT 1 AS x").isEmpty { return nil as Int64? }
          let id = try tx.insert("INSERT INTO t (x) VALUES (1)")
          return id
        }
        """,
        "there is no insert: end the INSERT with RETURNING and read the row"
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

    /// The plants' bodies without their faults: what refuses a plant is its fault, not the command.
    @Test func theSameCommandBuildsWhatIsWrittenRight() async throws {
      try await withScratch { folder in
        let control = try compile(
          """
          _ = try await db.write { tx in try tx.execute("DELETE FROM t"); return 1 }
          _ = try await db.read { tx in try tx.rows("SELECT 1 AS x").count }
          let kept: SQL = "SELECT 1 AS x"
          let value: SQLiteValue = try await db.read { tx in try tx.rows(kept)[0]["x"] }
          _ = try await db.writeWithoutForeignKeys { tx in try tx.row("SELECT \\(value) AS x") }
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
        #expect(planted.exit != 0, "\(name) built")
        #expect(
          planted.diagnostics.contains(plant.refusal),
          "refused for another reason: \(planted.diagnostics)")
      }
    }
  }
#endif
