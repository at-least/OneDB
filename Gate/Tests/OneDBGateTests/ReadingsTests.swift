import Foundation
import OneDBGate
import Testing

@Test func namesThatDifferByCaseAreFound() {
  let manifest = #"""
    .target(name: "Webp"), .target(name: "OneDB"),
    linkerSettings: [.linkedLibrary("webp")]
    """#
  let names = namesBuiltAndLinked(manifest: manifest) + namesLinked(modulemap: #"link "onedb""#)
  #expect(names == ["Webp", "OneDB", "webp", "onedb"])
  #expect(caseClashes(names) == ["OneDB and onedb", "Webp and webp"])
  #expect(caseClashes(["OneDB", "OneDB", "CSQLite"]).isEmpty)
}

@Test func linesAreNamedByFileAndNumber() {
  let text = "import Testing\n@testable import OneDB\nimport CSQLite\n"
  #expect(
    lines(of: text, file: "T.swift", holding: needsAnInternal) == [
      "T.swift:2: @testable import OneDB", "T.swift:3: import CSQLite",
    ])
}

@Test func onlyTheOneUnsafeFlagIsAllowed() {
  #expect(!holdsAnotherUnsafeFlag("  \(allowedUnsafeFlags),"))
  #expect(holdsAnotherUnsafeFlag(#"  .unsafeFlags(["-Ounchecked"]),"#))
  #expect(!holdsAnotherUnsafeFlag("  .define(\"NDEBUG\"),"))
}

@Test func sleepsAndUnboundedWaitsAreFound() {
  #expect(sleepsOrWaitsUnbounded("  Thread.sleep(forTimeInterval: 1)"))
  #expect(sleepsOrWaitsUnbounded("  semaphore.wait()"))
  #expect(sleepsOrWaitsUnbounded("  process.waitUntilExit()"))
  #expect(!sleepsOrWaitsUnbounded("  try await waitFor { done }"))
}

@Test func noticeNamesEachFilesHash() {
  let notice = "  SHA-256  aaaa\n  sqlite3.c SHA-256 bbbb\n  shell.c SHA-256 cccc\n"
  #expect(notedSHA256(notice: notice, file: "sqlite3.c") == "bbbb")
  #expect(notedSHA256(notice: notice, file: "shell.c") == "cccc")
  #expect(notedSHA256(notice: notice, file: "sqlite3.h") == nil)
}

@Test func upstreamCheckIsReadByItsStatusAndCVE() {
  let found =
    "SQLite: checked 3.43.0\n  OSV knows, affecting this commit: CVE-2023-7104 CVE-2024-0232\n"
  #expect(upstreamCheckFoundTheKnown(status: 1, output: found))
  #expect(!upstreamCheckFoundTheKnown(status: 2, output: found))
  #expect(!upstreamCheckFoundTheKnown(status: 1, output: "  newer upstream: 3.55.0\n"))
}
