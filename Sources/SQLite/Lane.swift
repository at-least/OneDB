// Threads that pull from one FIFO, chosen over an actor on a custom executor: a job is the whole synchronous
// transaction, so an actor would add nothing but a second queue, and the readers are a fair pool with no checkout
// step to leak a connection when its caller is cancelled.
import Dispatch
import Foundation
import Synchronization

final class Lane: Sendable {
  private let queue = Mutex<(jobs: [@Sendable (Connection) -> Void], isClosed: Bool)>(([], false))
  private let ready = DispatchSemaphore(value: 0)
  let threadCount: Int

  init(_ connections: [Connection], name: String) {
    threadCount = connections.count
    for (i, connection) in connections.enumerated() {
      let thread = Thread { [self] in serve(connection) }
      thread.name = "\(name) \(i)"
      // SQLite recurses on deep expressions and triggers: a main thread's stack, not a secondary one's 512 KiB
      thread.stackSize = 8 << 20
      thread.start()
    }
  }

  func close() {
    queue.withLock { $0.isClosed = true }
    for _ in 0..<threadCount { ready.signal() }
  }

  func perform<T: Sendable>(_ work: (Connection) throws -> T) async throws -> T {
    // the job holds `work` only until it runs or is cancelled, both before the caller resumes: it never escapes
    try await withoutActuallyEscaping(work) { work in
      let job = Job(work)
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          guard job.arm(continuation) else {
            continuation.resume(throwing: CancellationError())
            return
          }
          enqueue { job.run(on: $0) }
        }
      } onCancel: {
        job.cancel()
      }
    }
  }

  /// The tests' way to know a call is waiting; a cancelled job counts until a thread skips it.
  var queuedCount: Int { queue.withLock { $0.jobs.count } }

  private func enqueue(_ job: @escaping @Sendable (Connection) -> Void) {
    queue.withLock {
      // no thread is left to run it, and its caller would wait for good
      precondition(!$0.isClosed, "a call was queued on a database already let go")
      $0.jobs.append(job)
    }
    ready.signal()
  }

  /// The lane is closed only once no job is queued.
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
        return
      }
    }
  }
}

/// Every move between states is under the lock, and the work is dropped before the caller resumes.
private final class Job<T: Sendable>: @unchecked Sendable {
  typealias Work = (Connection) throws -> T

  private enum State {
    case made(Work)
    case queued(Work, CheckedContinuation<T, any Error>)
    case cancelledEarly
    case running
    case finished
  }

  private let lock = NSLock()
  private var state: State

  init(_ work: @escaping Work) { state = .made(work) }

  func arm(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
    lock.withLock {
      guard case .made(let work) = state else {
        state = .finished
        return false
      }
      state = .queued(work, continuation)
      return true
    }
  }

  func cancel() {
    let waiting: CheckedContinuation<T, any Error>? = lock.withLock {
      switch state {
      case .made:
        state = .cancelledEarly
        return nil
      case .queued(_, let continuation):
        state = .finished
        return continuation
      case .cancelledEarly, .running, .finished: return nil
      }
    }
    waiting?.resume(throwing: CancellationError())
  }

  func run(on connection: Connection) {
    var work: Work?
    let continuation: CheckedContinuation<T, any Error>? = lock.withLock {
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
    lock.withLock { state = .finished }
    continuation.resume(with: result)
  }
}
