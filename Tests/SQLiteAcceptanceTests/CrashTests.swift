// A process killed inside a write leaves the file whole: its committed row is there, its half transaction is not.
import Dispatch
import Foundation
import SQLite
import TestSupport
import Testing

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// The child started by posix_spawn, its stdout a pipe this test reads.
struct Child {
  let pid: pid_t
  let output: Int32

  init(_ executable: String, arguments: [String]) throws {
    var pipe: [Int32] = [0, 0]
    guard Foundation.pipe(&pipe) == 0 else { throw POSIXError(.EMFILE) }
    #if canImport(Darwin)
      var actions: posix_spawn_file_actions_t?
    #else
      var actions = posix_spawn_file_actions_t()
    #endif
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, pipe[1], 1)
    posix_spawn_file_actions_addclose(&actions, pipe[0])
    let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
    defer { for arg in argv { free(arg) } }
    var pid: pid_t = 0
    let code = posix_spawn(&pid, executable, &actions, nil, argv, environ)
    close(pipe[1])
    guard code == 0 else {
      close(pipe[0])
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .ENOENT)
    }
    self.pid = pid
    output = pipe[0]
  }

  /// The child's stdout up to its first newline, read on a dispatch thread; nil at end of file.
  func line() async -> String? {
    let output = output
    return await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while read(output, &byte, 1) == 1 {
          if byte == 10 {
            return continuation.resume(returning: String(decoding: bytes, as: UTF8.self))
          }
          bytes.append(byte)
        }
        continuation.resume(returning: nil)
      }
    }
  }

  /// Kills the child by its pid and reaps it; the signal it died of.
  func kill() -> Int32 {
    _ = Foundation.kill(pid, SIGKILL)
    var status: Int32 = 0
    waitpid(pid, &status, 0)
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
        try productsFolder().appending(path: "SQLiteCrashChild").path, arguments: [path])
      let said = await child.line()
      let wal =
        (try? FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int) ?? 0
      #expect(child.kill() == SIGKILL)
      #expect(said == "inside", "the child stopped before its transaction")
      // 200 rows of 64 KiB overflow SQLite's page cache: the half transaction's pages were in the WAL when it died
      #expect(wal > 4 << 20, "the WAL held \(wal) bytes")
      let db = try SQLiteDatabase(path: path)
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
