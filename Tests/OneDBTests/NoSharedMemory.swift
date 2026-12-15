import CSQLite
import Foundation

/// A VFS (SQLite's layer over the file system) that opens `fileName` through "unix-dotfile", which has no shared
/// memory, and every other file through "unix". SQLite keeps a file out of WAL only where it was opened without shared
/// memory, and `Connection.init` names no VFS, so this one is made the process's default.
enum NoSharedMemory {
  static let fileName = "no-shared-memory.db"

  /// The first read registers the VFS as the default of the whole test process, for good. False where SQLite has no VFS
  /// named "unix", or refused to register this one.
  static let isInstalledByFirstRead: Bool = {
    guard let standard = unsafe posix else { return false }
    let byName = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
    unsafe byName.initialize(to: standard.pointee)
    unsafe byName.pointee.pNext = nil
    unsafe byName.pointee.zName = unsafe UnsafePointer(strdup("unix-or-dotfile-by-name"))
    unsafe byName.pointee.xOpen = { _, name, file, flags, flagsOpened in
      let isNamed =
        unsafe name.map { unsafe String(cString: $0).hasSuffix(NoSharedMemory.fileName) } ?? false
      guard let vfs = unsafe isNamed ? dotfile : posix, let open = unsafe vfs.pointee.xOpen else {
        return SQLITE_CANTOPEN
      }
      return unsafe open(vfs, name, file, flags, flagsOpened)
    }
    return unsafe sqlite3_vfs_register(byName, 1) == SQLITE_OK
  }()
}

nonisolated(unsafe) private let posix = unsafe sqlite3_vfs_find("unix")
nonisolated(unsafe) private let dotfile = unsafe sqlite3_vfs_find("unix-dotfile")
