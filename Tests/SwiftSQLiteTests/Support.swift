// What the tests share: a file of each test's own, latches that hold a body where a test wants it, and an event log.
import Dispatch
import Foundation
import SwiftSQLite
import Synchronization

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
  var options = SQLiteOptions()
  options.readers = readers
  options.busyTimeout = busyTimeout
  let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path, options: options)
  try await db.write { tx in
    try tx.execute("CREATE TABLE IF NOT EXISTS \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}

func count(_ db: SQLiteDatabase) async throws -> Int64 {
  try await db.read { tx in try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"] ?? -1 }
}

/// A point a body stops at: it signals `entered` and waits for `release`, both on its own (the lane's) thread.
final class Latch: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  /// Called inside a body.
  func hold() {
    entered.signal()
    released.wait()
  }

  /// Waits until a body holds here, on a dispatch thread, so no thread of Swift's cooperative pool blocks.
  func waitEntered() async { await offPool(entered) }

  func release() { released.signal() }
}

/// Waits for `semaphore` on a dispatch thread.
func offPool(_ semaphore: DispatchSemaphore) async {
  await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
    DispatchQueue.global().async {
      semaphore.wait()
      continuation.resume()
    }
  }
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
