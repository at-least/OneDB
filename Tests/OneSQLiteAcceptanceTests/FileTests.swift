import Foundation
import OneSQLite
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
          "SQLiteDatabase(path: \(path.debugDescription), file: .madeIfMissing), a path holding a NUL, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(!FileManager.default.fileExists(atPath: before))
    }
  }
}
