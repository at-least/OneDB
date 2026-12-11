// What opening refuses, by the path it is given or by what the file there holds.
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
        Issue.record(
          "opening a path holding a NUL threw \(String(describing: refused)), want .cannotOpen with that path"
        )
        return
      }
      #expect(!FileManager.default.fileExists(atPath: before))
    }
  }
}
