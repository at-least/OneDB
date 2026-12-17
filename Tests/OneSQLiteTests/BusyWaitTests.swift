import Testing

@testable import OneSQLite

@Suite struct BusyWaitTests {
  /// The order a process with stretched timers makes: each pause lasts ten times what was asked, so pauses asked as 1
  /// and 2 milliseconds take the whole timeout of 30 by the clock, where the pauses asked for reach it at the 5th try.
  /// At most 2: a thread taken off its core during a pause makes it longer still, and fewer tries.
  @Test func aWaitWhosePausesRanLongEndsWhenTheClockSaysTheTimeoutPassed() {
    let wait = BusyWait(timeout: .milliseconds(30))
    let clock = SuspendingClock()
    var tries: Int32 = 0
    while tries < 1000,
      wait.pausesBeforeNextTry(
        afterTries: tries,
        pausing: { pause in
          let end = clock.now + pause * 10
          while clock.now < end {}
        })
    {
      tries += 1
    }
    #expect(
      tries <= 2,
      "the wait whose pauses lasted ten times their length ended after \(tries) tries, want 2 at most: what counts is how long the pauses took"
    )
  }

  /// SQLite's own count starts again at 0 for each call that waits.
  @Test func aNewWaitStartsWithNothingPaused() {
    let wait = BusyWait(timeout: .milliseconds(5))
    let clock = SuspendingClock()
    let spin: (Duration) -> Void = { pause in
      let end = clock.now + pause
      while clock.now < end {}
    }
    var tries: Int32 = 0
    while tries < 1000, wait.pausesBeforeNextTry(afterTries: tries, pausing: spin) { tries += 1 }
    #expect(wait.pausesBeforeNextTry(afterTries: 0, pausing: spin), "a new wait ended at once")
  }

  @Test func aWaitWhosePausesRanOnTimeGoesOnPastTheCountSQLiteWouldHaveEndedAt() {
    // SQLite's own count of its pauses ends a wait of 10 seconds at try 109
    #expect(
      BusyWait.nextPause(afterTries: 200, paused: .seconds(5), timeout: .seconds(10))
        == .milliseconds(100))
  }

  @Test func theLastPauseEndsAtTheTimeout() {
    #expect(
      BusyWait.nextPause(afterTries: 120, paused: .milliseconds(9_970), timeout: .seconds(10))
        == .milliseconds(30))
  }

  @Test func thePausesAreSQLitesOwnTheLastOneAgain() {
    let pauses = (0..<14).map {
      BusyWait.nextPause(afterTries: Int32($0), paused: .zero, timeout: .seconds(10))
    }
    #expect(
      pauses == [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100, 100, 100].map { .milliseconds($0) })
  }

  @Test func aTimeoutOfNothingEndsAtTheFirstTry() {
    #expect(BusyWait.nextPause(afterTries: 0, paused: .zero, timeout: .zero) == nil)
  }
}
