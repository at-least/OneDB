import Foundation
import OneDB
import TestSupport
import Testing

@Suite struct FileTests {
  @Test func aPathHoldingANULIsRefusedAndNoFileIsMade() async throws {
    try await withScratch { folder in
      let before = folder.appending(path: "short").path
      let path = before + "\0.db"
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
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
