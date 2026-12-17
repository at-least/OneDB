import Foundation
import OneGate
import Testing

@testable import OneSQLiteGate

/// Writes into `folder` a checkout of the files the checks read, each passing them, and returns `folder`.
func makeCheckout(in folder: String) throws -> String {
  let files = [
    "Gate/Package.swift": "",
    "Tests/OneSQLiteAcceptanceTests/A.swift": "import OneSQLite\n",
    "Tests/TestSupport/S.swift": "public import OneSQLite\n",
    "Tests/OneSQLiteTests/U.swift": "@testable import OneSQLite\n",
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
  for file in Repository.vendoredFiles {
    let digest = try answer(["openssl", "dgst", "-sha256", "-r", "\(folder)/\(file)"])
    notice += "  \(URL(filePath: file).lastPathComponent) SHA-256 \(digest.prefix { $0 != " " })\n"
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
  let names = try inFolder { folder in
    try Repository(root: makeCheckout(in: folder)).checks.map(\.name)
  }
  #expect(
    names == ["names", "boundary", "manifest", "vendored", "waits", "build"])
}

@Test func anAcceptanceTestThatNeedsAnInternalIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: makeCheckout(in: folder))
    try repository.refuseInternalsInAcceptanceTests()
    try append("@testable import OneSQLite", to: "\(folder)/Tests/OneSQLiteAcceptanceTests/A.swift")
    let refused = #expect(throws: Refused.self) {
      try repository.refuseInternalsInAcceptanceTests()
    }
    #expect(refused?.description.hasPrefix("Tests/OneSQLiteAcceptanceTests/A.swift:2: ") == true)
  }
}

@Test func aTestThatSleepsIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: makeCheckout(in: folder))
    try repository.refuseSleepsAndUnboundedWaitsInTests()
    try append("Thread.sleep(forTimeInterval: 1)", to: "\(folder)/Tests/OneSQLiteTests/U.swift")
    #expect(throws: Refused.self) { try repository.refuseSleepsAndUnboundedWaitsInTests() }
  }
}

@Test func aVendoredFileOtherThanNoticeNotesIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: makeCheckout(in: folder))
    try repository.refuseVendoredFilesOtherThanNoted()
    try append("// edited", to: "\(folder)/Sources/CSQLite/include/sqlite3.h")
    let refused = #expect(throws: Refused.self) {
      try repository.refuseVendoredFilesOtherThanNoted()
    }
    #expect(
      refused?.description.hasPrefix("Sources/CSQLite/include/sqlite3.h has SHA-256 ") == true)
  }
}

@Test func aVendoredFileNoticeDoesNotNameIsRefused() throws {
  try inFolder { folder in
    let repository = try Repository(root: makeCheckout(in: folder))
    try "no hash\n".write(toFile: "\(folder)/NOTICE", atomically: true, encoding: .utf8)
    let refused = #expect(throws: Refused.self) {
      try repository.refuseVendoredFilesOtherThanNoted()
    }
    #expect(
      refused?.description.contains(#"NOTICE has no line "  shell.c SHA-256 <hex>""#) == true)
  }
}

@Test func theNewsSaysAnEndTheUpstreamCheckDoesNotGive() throws {
  try inFolder { folder in
    let repository = try Repository(root: makeCheckout(in: folder))
    let script = "\(folder)/scripts/upstream-check.sh"
    try FileManager.default.createDirectory(
      atPath: "\(folder)/scripts", withIntermediateDirectories: true)
    for (status, lines) in [(2, 1), (3, 2)] {
      try "#!/bin/sh\necho news\nexit \(status)\n".write(
        toFile: script, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
      let news = try repository.upstreamNews()
      #expect(news.first == "news")
      #expect(news.count == lines)
    }
  }
}
