import Dispatch
import Foundation
import OneSQLite
import TestSupport
import Testing

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

struct Child {
  let pid: pid_t
  let output: Int32

  init(_ executable: String, arguments: [String]) throws {
    var pipe: [Int32] = [0, 0]
    guard unsafe Foundation.pipe(&pipe) == 0 else {
      let code = errno
      throw TestSupportFailure(
        "Child(_:arguments:) got no pipe for the output of \(executable): pipe() failed with errno \(code), \(unsafe String(cString: strerror(code))), wanted two file descriptors: "
          + "the fix cannot be known from here; look at that error, and at how many files this test process holds open against ulimit -n"
      )
    }
    #if canImport(Darwin)
      var actions: posix_spawn_file_actions_t?
    #else
      var actions = unsafe posix_spawn_file_actions_t()
    #endif
    unsafe posix_spawn_file_actions_init(&actions)
    defer { unsafe posix_spawn_file_actions_destroy(&actions) }
    unsafe posix_spawn_file_actions_adddup2(&actions, pipe[1], 1)
    unsafe posix_spawn_file_actions_addclose(&actions, pipe[0])
    let argv: [UnsafeMutablePointer<CChar>?] =
      unsafe ([executable] + arguments).map { unsafe strdup($0) } + [nil]
    defer { for unsafe arg in unsafe argv { unsafe free(arg) } }
    var pid: pid_t = 0
    let code = unsafe posix_spawn(&pid, executable, &actions, nil, argv, environ)
    close(pipe[1])
    guard code == 0 else {
      close(pipe[0])
      throw TestSupportFailure(
        "Child(_:arguments:) could not start \(executable) with \(arguments): posix_spawn gave \(code), \(unsafe String(cString: strerror(code))), wanted 0: "
          + "run swift build --build-tests, which builds the programs the tests start, and look whether that file is there"
      )
    }
    self.pid = pid
    output = pipe[0]
  }

  /// The next line the program prints, or nil once its output has ended; a last line without its newline is dropped.
  func nextLine() async -> String? {
    let output = output
    return await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while unsafe read(output, &byte, 1) == 1 {
          if byte == 10 {
            return continuation.resume(returning: String(decoding: bytes, as: UTF8.self))
          }
          bytes.append(byte)
        }
        continuation.resume(returning: nil)
      }
    }
  }

  /// Kills the program, waits for its end and closes its output. Returns the signal that ended it: SIGKILL, another
  /// where one had ended it before this call, or 0 where it had exited.
  func kill() -> Int32 {
    _ = Foundation.kill(pid, SIGKILL)
    var status: Int32 = 0
    unsafe waitpid(pid, &status, 0)
    close(output)
    return status & 0x7f
  }
}

@Suite struct CrashTests {
  @Test(.timeLimit(.minutes(1)))
  func aProcessKilledMidWriteLeavesTheFileWholeAndTheHalfWriteAbsent() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "crash.db").path
      let child = try Child(
        try productsFolder().appending(path: "OneSQLiteCrashChild").path, arguments: [path])
      let said = await child.nextLine()
      #expect(child.kill() == SIGKILL)
      #expect(
        said == "inside the second write transaction",
        "OneSQLiteCrashChild printed \(said ?? "nothing"), want \"inside the second write transaction\", which it prints once its second write holds 200 rows: what stopped it before is on standard error"
      )
      let wal = try #require(
        try FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int)
      // 200 rows of 64 KiB overflow SQLite's page cache, so the half transaction's pages reach the log before the kill
      #expect(wal > 4 << 20, "the WAL held \(wal) bytes")
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      let integrity: [String] = try await db.write { tx in
        try tx.rows("PRAGMA integrity_check").map { try $0["integrity_check"] }
      }
      #expect(integrity == ["ok"])
      let marks: [String] = try await db.read { tx in
        try tx.rows("SELECT \"mark\" FROM \"t\" ORDER BY \"id\"").map { try $0["mark"] }
      }
      #expect(marks == ["committed"])
    }
  }
}
