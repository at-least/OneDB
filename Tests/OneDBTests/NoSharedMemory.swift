import CSQLite
import Foundation

/// SQLite keeps a file out of WAL only where it was opened without shared memory, and `Connection.init` names no
/// VFS: so the default VFS opens `fileName` through "unix-dotfile", which has none, and every other file through
/// "unix".
enum NoSharedMemory {
  static let fileName = "no-shared-memory.db"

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
