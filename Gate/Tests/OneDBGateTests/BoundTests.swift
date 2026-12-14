import Foundation
import OneGate
import Testing

@testable import OneDBGate

@Test func aRunPastItsBoundIsEndedWithItsGroup() throws {
  try inFolder { folder in
    let started = ContinuousClock.now
    let ran = try Repository(root: try tree(in: folder)).bounded(
      ["sh", "-c", "echo $$ > pid; echo hung; exec sleep 60"], in: folder, seconds: 1)
    #expect(ContinuousClock.now - started < .seconds(15))
    #expect(ran.end == nil)
    #expect(ran.output == "hung\n")
    let pid = try #require(
      Int32(try String(contentsOfFile: "\(folder)/pid", encoding: .utf8).trimmed))
    #expect(kill(pid, 0) == -1)
  }
}

@Test func aRunWithinItsBoundGivesItsEndAndWhatItPrintedApart() throws {
  try inFolder { folder in
    let ran = try Repository(root: try tree(in: folder)).bounded(
      ["sh", "-c", "echo out; echo err >&2; exit 3"], in: folder, seconds: 30)
    #expect(ran.end == .exited(3))
    #expect(ran.output == "out\n")
    #expect(ran.errors == "err\n")
  }
}

extension String {
  var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
