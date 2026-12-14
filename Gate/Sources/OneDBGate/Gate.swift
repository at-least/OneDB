public import OneGate

extension Repository {
  public var parts: [Part] {
    [
      Part("onedb") { (steps) throws(PartStopped) in
        for check in checks {
          try steps.check(check.name) { try check.work() }
        }
        if let counts = try steps.step(
          "test", reads: ["Package.swift", "Sources", "Tests"], runTests)
        {
          steps.say("\(counts.values.reduce(0, +)) tests ran and passed")
        }
        // the script's own test; what OSV answers changes with no file changing, which gate test --all meets
        try steps.step("upstream", reads: ["scripts/upstream-check.sh"]) {
          try upstreamCheckFindsAKnownVulnerability()
        }
        // said, never judged: a release newer than the one carried would fail every change, whatever it touched
        if let news = try steps.step("news", upstreamNews) {
          for line in news { steps.say("upstream: \(line)") }
        }
      }
    ]
  }
}
