import CSQLite
import Foundation

/// A file SQLite will not put in WAL mode. No file on disk is one under SQLite's default VFS, and `Connection.init`
/// names no other: `PRAGMA journal_mode = WAL` answers the mode the file stays in, with no error, only where the
/// file was opened without shared memory. So the process's default VFS is replaced, once and for good, by one that
/// opens a database named `fileName` through SQLite's own "unix-dotfile" VFS, which has none, and every other file
/// through "unix" as before.
enum NoSharedMemory {
  static let fileName = "no-shared-memory.db"

  /// Whether the default VFS is the one described above; it is made so at the first ask.
  static let isInstalled: Bool = {
    guard let standard = posix else { return false }
    let byName = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
    byName.initialize(to: standard.pointee)
    byName.pointee.pNext = nil
    byName.pointee.zName = UnsafePointer(strdup("unix-or-dotfile-by-name"))
    byName.pointee.xOpen = { _, name, file, flags, flagsOpened in
      let isNamed = name.map { String(cString: $0).hasSuffix(NoSharedMemory.fileName) } ?? false
      guard let vfs = isNamed ? dotfile : posix, let open = vfs.pointee.xOpen else {
        return SQLITE_CANTOPEN
      }
      return open(vfs, name, file, flags, flagsOpened)
    }
    return sqlite3_vfs_register(byName, 1) == SQLITE_OK
  }()
}

nonisolated(unsafe) private let posix = sqlite3_vfs_find("unix")
nonisolated(unsafe) private let dotfile = sqlite3_vfs_find("unix-dotfile")
