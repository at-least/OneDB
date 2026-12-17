import OneSQLite
import TestSupport
import Testing

private enum Caller {
  @TaskLocal static var name = "nobody"
}

/// What a body sees of the task that called it, and what that task's cancellation does not reach.
@Suite(.timeLimit(.minutes(1))) struct CallerTests {
  @Test func aTaskLocalHasItsDefaultInABodyAndItsValueWhereItWasReadBeforeTheCall() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await Caller.$name.withValue("importer") {
        let captured = Caller.name
        let written = try await db.write { _ in [Caller.name, captured] }
        let read = try await db.read { _ in [Caller.name, captured] }
        #expect(written == ["nobody", "importer"], "in a write's body: \(written)")
        #expect(read == ["nobody", "importer"], "in a read's body: \(read)")
      }
    }
  }

  @Test func aBodyDoesNotSeeThatItsCallerWasCancelled() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let task = Task {
        try await db.write { _ in
          try latch.hold()
          return Task.isCancelled
        }
      }
      try await latch.waitEntered()
      task.cancel()
      latch.release()
      #expect(try await task.value == false)
    }
  }

  @available(macOS 27.0, iOS 27.0, *)
  @Test func aWriteOfACancelledCallerRunsInsideACancellationShield() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await runInCancelledTask {
        try await withTaskCancellationShield {
          _ = try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
        }
      }
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

  @Test func aWriteOfACancelledCallerRunsInATaskOfItsOwn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await runInCancelledTask {
        try await Task {
          _ = try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
        }.value
      }
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

  @Test func aReadRunsWhileAWriteIsUnderWayAndSeesTheRowsBeforeIt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latch = Latch()
      let write = Task {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try latch.hold()
        }
      }
      try await latch.waitEntered()
      // the write is held until this read has returned: a read that waited for it would end both by `patience`
      let seen = try await rowCountOfT(in: db)
      latch.release()
      try await write.value
      #expect(seen == 0, "the read saw \(seen) rows of a write not committed")
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }
}

/// Runs `body` in a task cancelled before it starts.
private func runInCancelledTask(_ body: @escaping @Sendable () async throws -> Void) async throws {
  let task = Task {
    unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
    guard Task.isCancelled else {
      throw TestSupportFailure(
        "runInCancelledTask(_:) in CallerTests.swift cancelled its task through withUnsafeCurrentTask and Task.isCancelled is false there, wanted true, so its body was not run: "
          + "look at what UnsafeCurrentTask.cancel() does in this toolchain")
    }
    try await body()
  }
  try await task.value
}
