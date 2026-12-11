// What the tests share: a file of each test's own, latches that hold a body where a test wants it, and an event log.
import Dispatch
import Foundation
import Synchronization

@testable import SwiftSQLite

/// The package's root, from this file's path.
let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent()

/// A folder of the test's own under .build, removed after `body`.
func withScratch<T>(_ body: (URL) async throws -> T) async throws -> T {
  let folder = packageRoot.appending(path: ".build/test-scratch/\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  return try await body(folder)
}

/// A database on a fresh file in `folder` with one table `t(x INTEGER NOT NULL)`.
func freshDatabase(_ folder: URL, readers: Int = 2, busyTimeout: Duration = .seconds(10))
  async throws
  -> SQLiteDatabase
{
  let db = try SQLiteDatabase(
    path: folder.appending(path: "test.db").path, readers: readers, busyTimeout: busyTimeout)
  try await db.write { tx in
    try tx.execute("CREATE TABLE IF NOT EXISTS \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}

func count(_ db: SQLiteDatabase) async throws -> Int64 {
  try await db.read { tx in try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"] ?? -1 }
}

/// The longest a test waits for anything. Past it the wait throws `NeverHappened` and its test fails where it stands:
/// a thread blocked for good is ended by no time limit, and hangs the run.
let patience = DispatchTimeInterval.seconds(20)

/// Waits for `semaphore` on the calling thread; false when `patience` ran out first.
func waited(_ semaphore: DispatchSemaphore) -> Bool {
  semaphore.wait(timeout: .now() + patience) == .success
}

/// A point a body stops at: it signals `entered` and waits for `release`, both on its own (the lane's) thread.
final class Latch: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  /// Called inside a body; throws when no release came within `patience`.
  func hold() throws {
    entered.signal()
    if !waited(released) { throw NeverHappened() }
  }

  /// Waits until a body holds here, on a dispatch thread, so no thread of Swift's cooperative pool blocks; throws
  /// when none came within `patience`.
  func waitEntered() async throws { try await offPool(entered) }

  func release() { released.signal() }
}

/// What a test waited for did not happen within `patience`.
struct NeverHappened: Error {}

/// Waits until `happened` answers true, giving the pool's thread away between looks; throws when `patience` ran out.
func until(_ happened: () -> Bool) async throws {
  let deadline = DispatchTime.now() + patience
  while !happened() {
    if DispatchTime.now() > deadline { throw NeverHappened() }
    await Task.yield()
  }
}

/// Waits for `semaphore` on a dispatch thread; throws when `patience` ran out first.
func offPool(_ semaphore: DispatchSemaphore) async throws {
  let came = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
    DispatchQueue.global().async { continuation.resume(returning: waited(semaphore)) }
  }
  if !came { throw NeverHappened() }
}

/// An ordered log of what happened, across threads.
final class Events: Sendable {
  private let all = Mutex<[String]>([])
  func add(_ event: String) { all.withLock { $0.append(event) } }
  var list: [String] { all.withLock { $0 } }
}

/// A count across threads.
final class Counter: Sendable {
  private let value = Mutex(0)
  func add() { value.withLock { $0 += 1 } }
  var now: Int { value.withLock { $0 } }
}

/// The path of each file this process holds open.
func openPaths() -> [String] {
  #if canImport(Darwin)
    return (0..<getdtablesize()).compactMap { descriptor in
      var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
      guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { return nil }
      return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
  #else
    let folder = "/proc/self/fd/"
    return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).compactMap {
      try? FileManager.default.destinationOfSymbolicLink(atPath: folder + $0)
    }
  #endif
}
