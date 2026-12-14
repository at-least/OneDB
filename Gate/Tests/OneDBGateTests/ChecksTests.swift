import Foundation
import OneGate
import Testing

@testable import OneDBGate

/// A repository of the files the checks read, each passing them.
func tree(in folder: String) throws -> String {
  let files = [
    "Gate/Package.swift": "",
    "Tests/OneDBAcceptanceTests/A.swift": "import OneDB\n",
    "Tests/TestSupport/S.swift": "public import OneDB\n",
    "Tests/OneDBTests/U.swift": "@testable import OneDB\n",
    "Sources/CSQLite/sqlite3.c": "c\n",
    "Sources/CSQLite/include/sqlite3.h": "h\n",
    "Sources/sqlite3/shell.c": "shell\n",
  ]
  for (file, text) in files {
    let url = URL(filePath: "\(folder)/\(file)")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
  }
  var notice = ""
  for file in ["sqlite3.c", "sqlite3.h", "shell.c"] {
    let path = files.keys.first { $0.hasSuffix("/\(file)") } ?? ""
    let digest = try answer(["openssl", "dgst", "-sha256", "-r", "\(folder)/\(path)"])
    notice += "  \(file) SHA-256 \(digest.prefix { $0 != " " })\n"
  }
  try notice.write(toFile: "\(folder)/NOTICE", atomically: true, encoding: .utf8)
  // the checks read the files git lists
  try run(["git", "init", "-q"], in: folder)
  return folder
}

private func append(_ line: String, to file: String) throws {
  let handle = try FileHandle(forWritingTo: URL(filePath: file))
  try handle.seekToEnd()
  try handle.write(contentsOf: Data("\(line)\n".utf8))
  try handle.close()
}

@Test func theChecksRunInTheirOrder() throws {
  let names = try inFolder { folder in try Repository(root: tree(in: folder)).checks.map(\.name) }
  #expect(
    names == ["format", "names", "boundary", "manifest", "settings", "vendored", "waits", "build"])
}

@Test func anAcceptanceTestThatNeedsAnInternalIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: tree(in: folder))
    try repository.refuseInternalsInAcceptanceTests()
    try append("@testable import OneDB", to: "\(folder)/Tests/OneDBAcceptanceTests/A.swift")
    let refused = #expect(throws: Refused.self) {
      try repository.refuseInternalsInAcceptanceTests()
    }
    #expect(refused?.description.hasPrefix("Tests/OneDBAcceptanceTests/A.swift:2: ") == true)
  }
}

@Test func aTestThatWaitsUnboundedIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: tree(in: folder))
    try repository.refuseUnboundedWaitsInTests()
    try append("Thread.sleep(forTimeInterval: 1)", to: "\(folder)/Tests/OneDBTests/U.swift")
    #expect(throws: Refused.self) { try repository.refuseUnboundedWaitsInTests() }
  }
}

@Test func aVendoredFileOtherThanNoticeNotesIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: tree(in: folder))
    try repository.refuseVendoredFilesOtherThanNoted()
    try append("// edited", to: "\(folder)/Sources/CSQLite/include/sqlite3.h")
    let refused = #expect(throws: Refused.self) {
      try repository.refuseVendoredFilesOtherThanNoted()
    }
    #expect(
      refused?.description.hasPrefix("Sources/CSQLite/include/sqlite3.h has SHA-256 ") == true)
  }
}
