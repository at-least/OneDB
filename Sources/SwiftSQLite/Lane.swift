// Where SQLite's blocking calls run: a lane is one FIFO of jobs and a thread of its own per connection (one for the
// writer, N for the readers), so a long query holds its own thread and never one of Swift's cooperative pool, and the
// writer runs one transaction at a time, BEGIN to COMMIT inside one job, with nothing to re-enter between.
//
// Chosen over an actor on a custom executor: a job here is the whole synchronous transaction, so an actor would add
// nothing but a second queue, and threads that pull from one FIFO give the readers a fair pool with no checkout step to
// leak a connection when its caller is cancelled.
import Dispatch
import Foundation
import Synchronization

protocol LaneJob: AnyObject, Sendable {
  /// Runs the job on `connection`, on the lane's thread, if it was not cancelled first.
  func run(on connection: Connection)
}

final class Lane: Sendable {
  private let queue = Mutex<(jobs: [any LaneJob], closed: Bool)>(([], false))
  private let ready = DispatchSemaphore(value: 0)
  private let threads: Int

  init(_ connections: [Connection], name: String) {
    threads = connections.count
    for (i, connection) in connections.enumerated() {
      let thread = Thread { [self] in serve(connection) }
      thread.name = "\(name) \(i)"
      // SQLite recurses on deep expressions and triggers: a main thread's stack, not a secondary one's 512 KiB
      thread.stackSize = 8 << 20
      thread.start()
    }
  }

  /// Ends the threads once the jobs queued are done; each closes its connection.
  func close() {
    queue.withLock { $0.closed = true }
    for _ in 0..<threads { ready.signal() }
  }

  /// Runs `work` on one of the lane's connections, in FIFO order, and returns what it returned or threw. A caller
  /// cancelled before its job starts gets `CancellationError` and the job never runs; once started, the job runs to
  /// its end and the caller gets its result.
  func perform<T: Sendable>(_ work: (Connection) throws -> T) async throws -> T {
    // the job holds `work` only until it runs or is cancelled, both before the caller resumes: it never escapes
    try await withoutActuallyEscaping(work) { work in
      let job = Job(work)
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          if job.arm(continuation) { enqueue(job) }
        }
      } onCancel: {
        job.cancel()
      }
    }
  }

  /// The jobs queued and not yet taken by a thread (cancelled ones included until a thread skips them): the tests'
  /// way to know a call is waiting.
  var queued: Int { queue.withLock { $0.jobs.count } }

  private func enqueue(_ job: any LaneJob) {
    queue.withLock { $0.jobs.append(job) }
    ready.signal()
  }

  private func serve(_ connection: Connection) {
    while true {
      ready.wait()
      let job: (any LaneJob)? = queue.withLock { $0.jobs.isEmpty ? nil : $0.jobs.removeFirst() }
      guard let job else {
        if queue.withLock({ $0.closed }) { break }
        continue
      }
      job.run(on: connection)
      // the one guard for every seam: no connection goes back to the lane inside a transaction
      connection.rollbackIfOpen()
    }
    connection.close()
  }
}

/// One call's work and its caller's continuation; every move between states is under the lock, and the work is
/// dropped before the caller resumes.
final class Job<T: Sendable>: LaneJob, @unchecked Sendable {
  typealias Work = (Connection) throws -> T

  private enum State {
    /// made, not yet queued
    case made(Work)
    /// queued, its caller waiting
    case queued(Work, CheckedContinuation<T, any Error>)
    /// cancelled before it was queued: `arm` resumes the caller
    case cancelledEarly
    case running
    case finished
  }

  private let lock = NSLock()
  private var state: State

  init(_ work: @escaping Work) { state = .made(work) }

  /// Takes the caller's continuation; false when the caller was cancelled already (it is resumed here, the job
  /// never queued).
  func arm(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
    let queued: Bool = lock.withLock {
      guard case .made(let work) = state else {
        state = .finished
        return false
      }
      state = .queued(work, continuation)
      return true
    }
    if !queued { continuation.resume(throwing: CancellationError()) }
    return queued
  }

  /// The caller was cancelled: a job not yet started never will be, and its caller resumes now.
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
