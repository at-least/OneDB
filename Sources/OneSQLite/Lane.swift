// Threads pulling one FIFO, not an actor on a custom executor: a job is a whole synchronous transaction, so an actor
// adds only a second queue, and a pool with no checkout step leaks no connection when its caller is cancelled.
import Dispatch
import Foundation
import Synchronization

/// One value given from the thread that made it to the one that takes it, which alone has it then: the first `take`
/// gives it, a later one nil.
final class Handover<Value>: Sendable {
  private let held: Mutex<Value?>

  init(_ value: sending Value) { held = Mutex(value) }

  func take() -> sending Value? {
    held.withLock { value in
      let taken = value
      value = nil
      return taken
    }
  }
}

final class Lane: Sendable {
  private struct State {
    var jobs: [@Sendable (Connection) -> Void] = []
    var takesCalls = true
    var isClosed = false
    var openConnections: Int
    var awaitingClose: [CheckedContinuation<Void, Never>] = []
  }

  private let queue: Mutex<State>
  private let ready = DispatchSemaphore(value: 0)
  let threadCount: Int

  init(_ connections: [Handover<Connection>], name: String) {
    threadCount = connections.count
    queue = Mutex(State(openConnections: connections.count))
    for (i, connection) in connections.enumerated() {
      let thread = Thread { [self] in
        guard let connection = connection.take() else {
          preconditionFailure("a connection is handed to one thread alone, once")
        }
        serve(connection)
      }
      thread.name = "\(name) \(i)"
      // SQLite recurses on deep expressions and triggers: a main thread's stack, not a secondary one's 512 KiB
      thread.stackSize = 8 << 20
      thread.start()
    }
  }

  func stopTakingCalls() {
    queue.withLock { $0.takesCalls = false }
  }

  func close() {
    let isFirstClose = queue.withLock { state in
      defer {
        state.takesCalls = false
        state.isClosed = true
      }
      return !state.isClosed
    }
    if isFirstClose { for _ in 0..<threadCount { ready.signal() } }
  }

  func closeAndWait() async {
    close()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let alreadyClosed = queue.withLock { state in
        if state.openConnections == 0 { return true }
        state.awaitingClose.append(continuation)
        return false
      }
      if alreadyClosed { continuation.resume() }
    }
  }

  func perform<T: Sendable>(
    within limit: ReadLimit? = nil, _ work: @Sendable (Connection) throws -> T
  ) async throws -> T {
    // the job holds `work` only until it runs or is refused, both before the caller resumes: it never escapes
    try await withoutActuallyEscaping(work) { work in
      let job = Job(work)
      let timer = limit.map { limit in
        Task {
          try await limit.waitUntilPassed()
          job.refuse(limit.neverStartedError)
          try await limit.interruptUntilCancelled()
        }
      }
      defer { timer?.cancel() }
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          guard job.arm(continuation) else { return }
          if !enqueue({ job.run(on: $0) }) { job.refuse(SQLiteError.closed) }
        }
      } onCancel: {
        job.refuse(CancellationError())
      }
    }
  }

  private func enqueue(_ job: @escaping @Sendable (Connection) -> Void) -> Bool {
    let taken = queue.withLock { state in
      guard state.takesCalls else { return false }
      state.jobs.append(job)
      return true
    }
    if taken { ready.signal() }
    return taken
  }

  private enum Next {
    case job(@Sendable (Connection) -> Void)
    case nothing
    case closed
  }

  private func serve(_ connection: Connection) {
    while true {
      ready.wait()
      let next: Next = queue.withLock {
        if !$0.jobs.isEmpty { return .job($0.jobs.removeFirst()) }
        return $0.isClosed ? .closed : .nothing
      }
      switch next {
      case .job(let run): run(connection)
      case .nothing: continue
      case .closed:
        connection.close()
        let waiting = queue.withLock { state in
          state.openConnections -= 1
          guard state.openConnections == 0 else { return [CheckedContinuation<Void, Never>]() }
          defer { state.awaitingClose = [] }
          return state.awaitingClose
        }
        for continuation in waiting { continuation.resume() }
        return
      }
    }
  }
}

/// The work is dropped before the caller resumes, as `perform`'s `withoutActuallyEscaping` requires.
private final class Job<T: Sendable>: Sendable {
  typealias Work = @Sendable (Connection) throws -> T

  private enum State {
    case made(Work)
    case queued(Work, CheckedContinuation<T, any Error>)
    case refusedEarly(any Error)
    case running
    case finished
  }

  private let state: Mutex<State>

  init(_ work: @escaping Work) { state = Mutex(.made(work)) }

  /// False when the job was refused before: the caller has then been resumed with that error.
  func arm(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
    let refusal: (any Error)? = state.withLock { state in
      switch state {
      case .made(let work):
        state = .queued(work, continuation)
        return nil
      case .refusedEarly(let error):
        state = .finished
        return error
      case .queued, .running, .finished: preconditionFailure("a job is armed once")
      }
    }
    if let refusal { continuation.resume(throwing: refusal) }
    return refusal == nil
  }

  func refuse(_ error: any Error) {
    let waiting: CheckedContinuation<T, any Error>? = state.withLock { state in
      switch state {
      case .made:
        state = .refusedEarly(error)
        return nil
      case .queued(_, let continuation):
        state = .finished
        return continuation
      case .refusedEarly, .running, .finished: return nil
      }
    }
    waiting?.resume(throwing: error)
  }

  func run(on connection: Connection) {
    var work: Work?
    let continuation: CheckedContinuation<T, any Error>? = state.withLock { state in
      guard case .queued(let queuedWork, let continuation) = state else { return nil }
      work = queuedWork
      state = .running
      return continuation
    }
    guard let continuation else { return }
    let result = Result<T, any Error> {
      guard let work else { preconditionFailure("a queued job holds its work") }
      return try work(connection)
    }
    work = nil
    state.withLock { $0 = .finished }
    continuation.resume(with: result)
  }
}
