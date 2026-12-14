import Foundation
import OneDBGate
import Testing

@Test func namesThatDifferByCaseAreFound() {
  let manifest = #"""
    .target(name: "Webp"), .target(name: "OneDB"),
    linkerSettings: [.linkedLibrary("webp")]
    """#
  let names = namesBuilt(manifest: manifest) + namesLinked(modulemap: #"link "onedb""#)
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

@Test func unboundedWaitsAreFound() {
  #expect(waitsUnbounded("  Thread.sleep(forTimeInterval: 1)"))
  #expect(waitsUnbounded("  semaphore.wait()"))
  #expect(waitsUnbounded("  process.waitUntilExit()"))
  #expect(!waitsUnbounded("  try await waitFor { done }"))
}

@Test func noticeNamesEachFilesHash() {
  let notice = "  SHA-256  aaaa\n  sqlite3.c SHA-256 bbbb\n  shell.c SHA-256 cccc\n"
  #expect(notedSHA256(notice: notice, file: "sqlite3.c") == "bbbb")
  #expect(notedSHA256(notice: notice, file: "shell.c") == "cccc")
  #expect(notedSHA256(notice: notice, file: "sqlite3.h") == nil)
}

private func dump(_ settings: String) -> String {
  #"""
  {"targets": [{"name": "CSQLite", "settings": []},
    {"name": "OneDB", "settings": [\#(settings)]}]}
  """#
}

private let strict = #"""
  {"tool": "swift", "kind": {"treatAllWarnings": {"_0": "error"}}},
  {"tool": "swift", "kind": {"enableUpcomingFeature": {"_0": "ExistentialAny"}}},
  {"tool": "swift", "kind": {"enableUpcomingFeature": {"_0": "MemberImportVisibility"}}},
  {"tool": "swift", "kind": {"enableUpcomingFeature": {"_0": "InternalImportsByDefault"}}},
  {"tool": "swift", "kind": {"strictMemorySafety": {}}}
  """#

@Test func targetsAreHeldToStrict() throws {
  #expect(try targetsOffStrict(dump: dump(strict)).isEmpty)
  let later =
    #", {"tool": "swift", "kind": {"treatWarning": {"_0": "StrictMemorySafety", "_1": "warning"}}}"#
  #expect(try targetsOffStrict(dump: dump(strict + later)).count == 1)
  #expect(try targetsOffStrict(dump: dump("")) == ["target OneDB is built with []"])
  let conditioned = strict.replacingOccurrences(
    of: #""kind": {"strictMemorySafety": {}}"#,
    with: #""kind": {"strictMemorySafety": {}}, "condition": {"config": "debug"}"#)
  #expect(try targetsOffStrict(dump: dump(conditioned)).count == 1)
  // a C setting is not Swift's
  let c = #", {"tool": "c", "kind": {"define": {"_0": "X"}}}"#
  #expect(try targetsOffStrict(dump: dump(strict + c)).isEmpty)
}

@Test func upstreamCheckIsReadByItsStatusAndCVE() {
  let found =
    "SQLite: checked 3.43.0\n  OSV knows, affecting this commit: CVE-2023-7104 CVE-2024-0232\n"
  #expect(upstreamCheckFoundTheKnown(status: 1, output: found))
  #expect(!upstreamCheckFoundTheKnown(status: 2, output: found))
  #expect(!upstreamCheckFoundTheKnown(status: 1, output: "  newer upstream: 3.55.0\n"))
}

@Test func theTestsStartedAndNotEndedAreNamed() {
  let output = """
    ◇ Suite OrderTests started.
    ◇ Test hangs() started.
    ◇ Test passes() started.
    ◇ Test fails(when:) started.
    ◇ Test `a raw name` started.
    ✔ Test passes() passed after 0.001 seconds.
    ✘ Test fails(when:) failed after 0.002 seconds with 1 issue.
    ✘ Test fails(when:) recorded an issue at X.swift:3:5: Expectation failed
    """
  #expect(testsStartedAndNotEnded(output) == ["hangs()", "`a raw name`"])
}
