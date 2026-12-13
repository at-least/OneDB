import Dispatch
import Foundation
import OneDB
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  /// SQLite's own program, built beside the package: what it says of a statement's plan is what the package does.
  @Suite(.timeLimit(.minutes(1))) struct ProgramTests {
    @Test func theProgramIsThePackagesOwnSQLiteWithTheSameOptions() async throws {
      try await withScratch { folder in
        let db = try await freshDatabase(folder)
        let own: [String] = try await db.read { tx in
          try tx.values("SELECT sqlite_source_id()") + tx.values("PRAGMA compile_options")
        }
        let said = try await sqlite3(
          folder, "SELECT sqlite_source_id()", "PRAGMA compile_options")
        #expect(said == own)
      }
    }

    @Test func theProgramPlansAStatementOfAFileThePackageHasOpenAsThePackageDoes() async throws {
      try await withScratch { folder in
        let db = try await freshDatabase(folder)
        try await db.write { tx in try tx.execute("CREATE INDEX \"byX\" ON \"t\" (\"x\")") }
        let planned: SQL = "DELETE FROM \"t\" WHERE \"x\" = \(1)"
        let own = try await db.read { tx in
          try tx.rows("EXPLAIN QUERY PLAN \(sql: planned)").map { try $0["detail"] as String }
        }
        #expect(own == ["SEARCH t USING INDEX byX (x=?)"])
        let said = try await sqlite3(folder, "EXPLAIN QUERY PLAN \(planned.text)")
        #expect(said == ["QUERY PLAN", "`--" + own[0]])
      }
    }
  }

  /// The lines it prints for each of `statements` on the file `freshDatabase` makes, opened for reading alone.
  private func sqlite3(_ folder: URL, _ statements: String...) async throws -> [String] {
    let program = try Child(
      try productsFolder().appending(path: "sqlite3").path,
      // -init: not the settings of whoever runs the tests
      arguments: [
        "-init", "/dev/null", "-batch", "-readonly", folder.appending(path: "test.db").path,
      ] + statements)
    // ended at `patience`, its output ends too
    let end = DispatchWorkItem { _ = Foundation.kill(program.pid, SIGKILL) }
    DispatchQueue.global().asyncAfter(deadline: .now() + patience, execute: end)
    defer {
      end.cancel()
      _ = program.kill()
    }
    var lines: [String] = []
    while let line = await program.line() { lines.append(line) }
    return lines
  }
#endif
