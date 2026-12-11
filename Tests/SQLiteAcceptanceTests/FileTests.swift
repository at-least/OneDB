// The file is an ordinary SQLite file: another library's connection may have made it and left it out of WAL, and
// another connection reads it while this package holds it open.
import Foundation
import SQLite
import TestSupport
import Testing

@Suite struct FileTests {
  /// C ends a string at a NUL: the file opened would be the one named by what stands before it.
  @Test func aPathHoldingANULIsRefusedAndNoFileIsMade() async throws {
    try await withScratch { folder in
      let before = folder.appending(path: "short").path
      let path = before + "\0.db"
      let refused = #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path) }
      guard case .cannotOpen(path, _) = refused else {
        Issue.record("\(String(describing: refused))")
        return
      }
      #expect(!FileManager.default.fileExists(atPath: before))
    }
  }
}
