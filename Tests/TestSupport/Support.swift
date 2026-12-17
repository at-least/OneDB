public import Dispatch
public import Foundation
public import OneSQLite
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
  let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path, file: .mustBeNew)
  try await db.write { tx in
    try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}

public func rowCountOfT(in db: SQLiteDatabase, file: String = #fileID, line: Int = #line)
  async throws -> Int64
{
  let rows: Int64? = try await db.read { tx in
    try tx.row("SELECT count(*) AS \"n\" FROM \"t\"")?["n"]
  }
  guard let rows else {
    throw TestSupportFailure(
      "rowCountOfT(in:), called at \(file):\(line), got no number from SELECT count(*) AS \"n\" FROM \"t\", wanted the one row SQLite always gives for it: "
        + "look at how OneSQLite's tx.row reads a row, in Sources/OneSQLite/Database.swift and Sources/OneSQLite/Row.swift"
    )
  }
  return rows
}

/// A statement that counts to 100,000,000. It runs far past any test's limit, yet ends: a limit that stops nothing
/// fails its test and blocks no thread for good.
public let longCount: SQL =
  "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 100000000) SELECT count(*) AS \"n\" FROM \"c\""

/// The longest a wait of this file lasts before it throws `NeverHappened`.
public let patience = DispatchTimeInterval.seconds(20)

public func waitFor(
  _ semaphore: DispatchSemaphore, awaiting event: String,
  file: String = #fileID, line: Int = #line
) throws {
  if semaphore.wait(timeout: .now() + patience) != .success {
    throw NeverHappened(event, file: file, line: line)
  }
}

public final class Latch: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  public init() {}

  public func hold(file: String = #fileID, line: Int = #line) throws {
    entered.signal()
    try waitFor(released, awaiting: "release() of the Latch held here", file: file, line: line)
  }

  public func waitEntered(file: String = #fileID, line: Int = #line) async throws {
    try await waitOffPool(
      for: entered, awaiting: "a call of hold() on this Latch", file: file, line: line)
  }

  public func release() { released.signal() }
}

/// Thrown by a wait whose time ran out before what it waited for. Carries its own file and line: a
/// test's thrown error is reported with no line of its own.
public struct NeverHappened: Error, CustomStringConvertible {
  public let event: String
  public let waited: DispatchTimeInterval
  public let file: String
  public let line: Int
  public init(
    _ event: String, waited: DispatchTimeInterval = patience, file: String = #fileID,
    line: Int = #line
  ) {
    self.event = event
    self.waited = waited
    self.file = file
    self.line = line
  }
  public var description: String {
    "the wait at \(file):\(line) waited \(waited) for \(event), which did not happen: the fix cannot be known from here; "
      + "look at the code that should make it happen, whether it ran, threw or is itself blocked"
  }
}

/// Thrown when a helper of this file cannot give what it is for. `description` is the whole of what it says.
public struct TestSupportFailure: Error, CustomStringConvertible {
  public let description: String
  public init(_ description: String) { self.description = description }
}

public func until(
  _ happened: () throws -> Bool, awaiting event: String, file: String = #fileID, line: Int = #line
) async throws {
  let deadline = DispatchTime.now() + patience
  while try !happened() {
    if DispatchTime.now() > deadline { throw NeverHappened(event, file: file, line: line) }
    await Task.yield()
  }
}

public func until(
  _ happened: () -> Bool, after step: () async throws -> Void,
  awaiting event: String, file: String = #fileID, line: Int = #line
) async throws {
  let deadline = DispatchTime.now() + patience
  while true {
    try await step()
    if happened() { return }
    if DispatchTime.now() > deadline { throw NeverHappened(event, file: file, line: line) }
    await Task.yield()
  }
}

public func untilCloseBegan(
  refusing call: () async throws -> Void, file: String = #fileID, line: Int = #line
) async throws {
  let refusals = Counter()
  try await until(
    { refusals.now > 0 },
    after: {
      do { try await call() } catch SQLiteError.closed { refusals.add() }
    },
    awaiting:
      "the call given to untilCloseBegan to throw SQLiteError.closed, as it does once close() began",
    file: file, line: line)
}

public func waitOffPool(
  for semaphore: DispatchSemaphore, awaiting event: String,
  file: String = #fileID, line: Int = #line
) async throws {
  try await withCheckedThrowingContinuation {
    (continuation: CheckedContinuation<Void, any Error>) in
    DispatchQueue.global().async {
      continuation.resume(
        with: Result {
          try waitFor(semaphore, awaiting: event, file: file, line: line)
        })
    }
  }
}

/// Runs the tasks started on it one at a time, each to its first wait, in the order started: without it no test could
/// say which of two tasks called first.
public final class CallOrder: TaskExecutor {
  private let queue = DispatchQueue(label: "calls in order")
  public init() {}

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    queue.async { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }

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

/// The paths of the files this process holds open. Throws where they cannot be listed, as an empty list would say that
/// none is open.
public func openPaths(file: String = #fileID, line: Int = #line) throws -> [String] {
  #if canImport(Darwin)
    return (0..<getdtablesize()).compactMap { descriptor in
      var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
      guard unsafe fcntl(descriptor, F_GETPATH, &buffer) != -1 else { return nil }
      return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
  #else
    let folder = "/proc/self/fd/"
    let descriptors: [String]
    do {
      descriptors = try FileManager.default.contentsOfDirectory(atPath: folder)
    } catch {
      throw TestSupportFailure(
        "openPaths(), called at \(file):\(line), could not list \(folder): \(error); wanted one entry there for each file this process holds open: "
          + "the fix cannot be known from here; look whether /proc is mounted where the tests run, and how many files this process holds open"
      )
    }
    return descriptors.compactMap {
      // nil: a descriptor closed since the listing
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

public func childIDs(in db: SQLiteDatabase) async throws -> [Int64] {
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
  let file = "Tests/TestSupport/Goldens/grdb-dates.tsv"
  let restore =
    "restore it with git checkout HEAD -- \(file), or from the commit that last held it whole (git log -- \(file)), then run swift build --build-tests"
  guard let url = Bundle.module.url(forResource: "Goldens/grdb-dates", withExtension: "tsv") else {
    throw TestSupportFailure(
      "goldenDates() found no Goldens/grdb-dates.tsv in \(Bundle.module.bundlePath), wanted the copy the build makes of \(file): "
        + restore)
  }
  return try String(contentsOf: url, encoding: .utf8).split(
    separator: "\n", omittingEmptySubsequences: false
  ).enumerated().filter { !$0.element.isEmpty }.map { index, line in
    let fields = line.split(separator: "\t").map(String.init)
    guard fields.count == 3, let bits = UInt64(fields[0], radix: 16),
      let back = UInt64(fields[2], radix: 16)
    else {
      throw TestSupportFailure(
        "\(file):\(index + 1): found \"\(line)\", wanted three fields parted by tabs: a date's seconds since 2001 as the hexadecimal bits of a Double, "
          + "the text stored for it, and the bits of the date read back from that text: \(restore)")
    }
    return GoldenDate(
      date: Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits)), text: fields[1],
      readBack: back)
  }
}
