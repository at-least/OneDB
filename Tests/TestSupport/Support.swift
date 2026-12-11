// What the tests of both targets share, through the library's public API alone: a file of each test's own, latches
// that hold a body where a test wants it, and an event log.
import Dispatch
import Foundation
import SQLite
import Synchronization

/// The package's root, from this file's path.
public let packageRoot = URL(filePath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent()
  .deletingLastPathComponent()

/// A folder of the test's own under .build, removed after `body`.
public func withScratch<T>(_ body: (URL) async throws -> T) async throws -> T {
  let folder = packageRoot.appending(path: ".build/test-scratch/\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  return try await body(folder)
}

/// A database on a fresh file in `folder`, opened as a caller opens one, with one table `t(x INTEGER NOT NULL)`.
public func freshDatabase(_ folder: URL) async throws -> SQLiteDatabase {
  let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path)
  try await db.write { tx in
    try tx.execute("CREATE TABLE IF NOT EXISTS \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}

public func count(_ db: SQLiteDatabase) async throws -> Int64 {
  try await db.read { tx in try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"] ?? -1 }
}

/// The longest a test waits for anything. Past it the wait throws `NeverHappened` and its test fails where it stands:
/// a thread blocked for good is ended by no time limit, and hangs the run.
public let patience = DispatchTimeInterval.seconds(20)

/// Waits for `semaphore` on the calling thread; false when `patience` ran out first.
public func waited(_ semaphore: DispatchSemaphore) -> Bool {
  semaphore.wait(timeout: .now() + patience) == .success
}

/// A point a body stops at: it signals `entered` and waits for `release`, both on its own (the lane's) thread.
public final class Latch: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  public init() {}

  /// Called inside a body; throws when no release came within `patience`.
  public func hold() throws {
    entered.signal()
    if !waited(released) { throw NeverHappened() }
  }

  /// Waits until a body holds here, on a dispatch thread, so no thread of Swift's cooperative pool blocks; throws
  /// when none came within `patience`.
  public func waitEntered() async throws { try await offPool(entered) }

  public func release() { released.signal() }
}

/// What a test waited for did not happen within `patience`.
public struct NeverHappened: Error {
  public init() {}
}

/// Waits until `happened` answers true, giving the pool's thread away between looks; throws when `patience` ran out.
public func until(_ happened: () -> Bool) async throws {
  let deadline = DispatchTime.now() + patience
  while !happened() {
    if DispatchTime.now() > deadline { throw NeverHappened() }
    await Task.yield()
  }
}

/// Waits for `semaphore` on a dispatch thread; throws when `patience` ran out first.
public func offPool(_ semaphore: DispatchSemaphore) async throws {
  let came = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
    DispatchQueue.global().async { continuation.resume(returning: waited(semaphore)) }
  }
  if !came { throw NeverHappened() }
}

/// An ordered log of what happened, across threads.
public final class Events: Sendable {
  private let all = Mutex<[String]>([])
  public init() {}
  public func add(_ event: String) { all.withLock { $0.append(event) } }
  public var list: [String] { all.withLock { $0 } }
}

/// A count across threads.
public final class Counter: Sendable {
  private let value = Mutex(0)
  public init() {}
  public func add() { value.withLock { $0 += 1 } }
  public var now: Int { value.withLock { $0 } }
}

/// The path of each file this process holds open.
public func openPaths() -> [String] {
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

// MARK: a write without foreign keys

/// A database with a parent of one row, and a child row whose reference deletes it with its parent.
public func family(_ folder: URL) async throws -> SQLiteDatabase {
  let db = try await freshDatabase(folder)
  try await db.write { tx in
    try tx.execute("CREATE TABLE \"parents\" (\"id\" INTEGER PRIMARY KEY) STRICT")
    try tx.execute(
      "CREATE TABLE \"children\" (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER NOT NULL REFERENCES \"parents\"(\"id\") ON DELETE CASCADE) STRICT"
    )
    try tx.execute("INSERT INTO \"parents\" (\"id\") VALUES (1)")
    try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (10, 1)")
  }
  return db
}

/// The rebuild of `parents` with a column more, as a migration writes it.
public func rebuildParents(_ tx: SQLiteWriteTx, copying: Bool) throws {
  try tx.execute(
    "CREATE TABLE \"parents_new\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT) STRICT")
  if copying {
    try tx.execute("INSERT INTO \"parents_new\" (\"id\") SELECT \"id\" FROM \"parents\"")
  }
  try tx.execute("DROP TABLE \"parents\"")
  try tx.execute("ALTER TABLE \"parents_new\" RENAME TO \"parents\"")
}

public func children(_ db: SQLiteDatabase) async throws -> [Int64] {
  try await db.read { tx in
    try tx.rows("SELECT \"id\" FROM \"children\" ORDER BY \"id\"").map { try $0["id"] }
  }
}

/// One line of GRDB's dates: an instant's bits, the text GRDB stores for it, and the bits GRDB reads back from that text.
public struct GoldenDate: Sendable {
  public let date: Date
  public let text: String
  public let readBack: UInt64
}

/// The 9009 instants in Goldens/grdb-dates.tsv, written by GRDB.
public func goldenDates() throws -> [GoldenDate] {
  guard let url = Bundle.module.url(forResource: "Goldens/grdb-dates", withExtension: "tsv") else {
    throw CocoaError(.fileNoSuchFile)
  }
  return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
    let fields = line.split(separator: "\t").map(String.init)
    guard fields.count == 3, let bits = UInt64(fields[0], radix: 16),
      let back = UInt64(fields[2], radix: 16)
    else { throw CocoaError(.fileReadCorruptFile) }
    return GoldenDate(
      date: Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits)), text: fields[1],
      readBack: back)
  }
}
