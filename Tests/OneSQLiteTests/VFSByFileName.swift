import CSQLite
import Foundation
import Synchronization

/// A VFS (SQLite's layer over the file system) that treats two file names apart and opens every other file through
/// "unix". `Connection.init` names no VFS, so this one is made the process's default.
enum VFSByFileName {
  /// Opened through "unix-dotfile", which has no shared memory: SQLite keeps a file out of WAL only where it was opened
  /// without it.
  static let withoutSharedMemory = "no-shared-memory.db"
  /// Opened three times in the life of the process, and refused after: for one test alone.
  static let refusedFromItsFourthOpen = "refused-from-its-fourth-open.db"
  static let opensOfTheRefused = Atomic(0)

  /// The first read registers the VFS as the default of the whole test process, for good. False where SQLite has no VFS
  /// named "unix", or refused to register this one.
  static let isInstalledByFirstRead: Bool = {
    guard let standard = unsafe posix else { return false }
    let byName = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
    unsafe byName.initialize(to: standard.pointee)
    unsafe byName.pointee.pNext = nil
    unsafe byName.pointee.zName = unsafe UnsafePointer(strdup("unix-by-file-name"))
    unsafe byName.pointee.xOpen = { _, name, file, flags, flagsOpened in
      let path = unsafe name.map { unsafe String(cString: $0) } ?? ""
      if path.hasSuffix(VFSByFileName.refusedFromItsFourthOpen),
        VFSByFileName.opensOfTheRefused.add(1, ordering: .relaxed).newValue > 3
      {
        // SQLite closes a file whose methods are set, though its open failed
        unsafe file?.pointee.pMethods = nil
        // as where the process may open no more files: the package tells a missing file by this number
        errno = EMFILE
        return SQLITE_CANTOPEN
      }
      let isWithoutSharedMemory = path.hasSuffix(VFSByFileName.withoutSharedMemory)
      guard let vfs = unsafe isWithoutSharedMemory ? dotfile : posix,
        let open = unsafe vfs.pointee.xOpen
      else { return SQLITE_CANTOPEN }
      return unsafe open(vfs, name, file, flags, flagsOpened)
    }
    return unsafe sqlite3_vfs_register(byName, 1) == SQLITE_OK
  }()
}

nonisolated(unsafe) private let posix: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix")
nonisolated(unsafe) private let dotfile: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix-dotfile")
