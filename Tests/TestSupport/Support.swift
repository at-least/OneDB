import Dispatch
import Foundation
import OneDB
import Synchronization

public let packageRoot = URL(filePath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent()
  .deletingLastPathComponent()

public func withScratch<T>(_ body: (URL) async throws -> T) async throws -> T {
  let folder = packageRoot.appending(path: ".build/test-scratch/\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  return try await body(folder)
}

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

/// The longest a test waits for anything; past it the wait throws `NeverHappened`.
public let patience = DispatchTimeInterval.seconds(20)

public func waitFor(
  _ semaphore: DispatchSemaphore, file: String = #fileID, line: Int = #line
) throws {
  if semaphore.wait(timeout: .now() + patience) != .success {
    throw NeverHappened(file: file, line: line)
  }
}

public final class Latch: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  public init() {}

  public func hold(file: String = #fileID, line: Int = #line) throws {
    entered.signal()
    try waitFor(released, file: file, line: line)
  }

  public func waitEntered(file: String = #fileID, line: Int = #line) async throws {
    try await offPool(entered, file: file, line: line)
  }

  public func release() { released.signal() }
}

/// The wait that ran out, by where its test wrote it: a test's thrown error is reported with no line of its own.
public struct NeverHappened: Error, CustomStringConvertible {
  public let file: String
  public let line: Int
  public init(file: String = #fileID, line: Int = #line) {
    self.file = file
    self.line = line
  }
  public var description: String { "the wait at \(file):\(line) ran out of patience" }
}

public func until(_ happened: () -> Bool, file: String = #fileID, line: Int = #line) async throws {
  let deadline = DispatchTime.now() + patience
  while !happened() {
    if DispatchTime.now() > deadline { throw NeverHappened(file: file, line: line) }
    await Task.yield()
  }
}

/// Runs `step` again and again until `happened` answers true after one; throws when `patience` ran out.
public func until(
  _ happened: () -> Bool, after step: () async throws -> Void, file: String = #fileID,
  line: Int = #line
) async throws {
  let deadline = DispatchTime.now() + patience
  while true {
    try await step()
    if happened() { return }
    if DispatchTime.now() > deadline { throw NeverHappened(file: file, line: line) }
    await Task.yield()
  }
}

public func offPool(
  _ semaphore: DispatchSemaphore, file: String = #fileID, line: Int = #line
) async throws {
  try await withCheckedThrowingContinuation {
    (continuation: CheckedContinuation<Void, any Error>) in
    DispatchQueue.global().async {
      continuation.resume(with: Result { try waitFor(semaphore, file: file, line: line) })
    }
  }
}

/// Tasks started on it (`Task(executorPreference:)`) run one at a time, each from its start to its first wait, in the
/// order started: the call a task makes first thing is queued before the one a later task makes. Without it no
/// test could say which of two tasks called first.
public final class CallOrder: TaskExecutor {
  private let queue = DispatchQueue(label: "calls in order")
  public init() {}

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }

  /// Returns once every task started on it so far has made its first call.
  public func allCalled() async {
    await Task(executorPreference: self) {}.value
  }
}

public final class Events: Sendable {
  private let all = Mutex<[String]>([])
  public init() {}
  public func add(_ event: String) { all.withLock { $0.append(event) } }
  public var list: [String] { all.withLock { $0 } }
}

public final class Counter: Sendable {
  private let value = Mutex(0)
  public init() {}
  public func add() { value.withLock { $0 += 1 } }
  public var now: Int { value.withLock { $0 } }
}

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

public struct GoldenDate: Sendable {
  public let date: Date
  public let text: String
  public let readBack: UInt64
}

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
