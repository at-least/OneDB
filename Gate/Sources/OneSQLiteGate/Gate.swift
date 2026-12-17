public import OneGate

extension Repository {
  public var parts: [Part] {
    [
      Part("onesqlite") { (steps) throws(PartStopped) in
        for check in checks {
          try steps.check(check.name) { try check.work() }
        }
        if let counts = try steps.step(
          "test", reads: ["Package.swift", "Sources", "Tests"], runTests)
        {
          steps.say("\(counts.values.reduce(0, +)) tests ran and passed")
        }
        // tests the script itself, so it runs when the script changed; OSV's answer may change while no file does,
        // and gate test --all, which runs every step, is what meets that
        try steps.step("upstream", reads: ["scripts/upstream-check.sh"]) {
          try refuseUpstreamCheckThatMissesAKnownVulnerability()
        }
        // said, never judged: a release newer than the one carried would fail every change, whatever it touched
        if let news = try steps.step("news", upstreamNews) {
          for line in news { steps.say("upstream: \(line)") }
        }
      }
    ]
  }
}
