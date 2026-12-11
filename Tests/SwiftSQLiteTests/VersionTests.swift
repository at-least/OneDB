// The SQLite linked is the one vendored, built with the options Package.swift states.
import CSwiftSQLite
import SwiftSQLite
import Testing

/// `PRAGMA compile_options` of the build, but `COMPILER=` (which names the compiler's version): Package.swift's defines
/// and what SQLite reports of its own defaults. A define added, dropped or changed there changes this list.
let statedCompileOptions = [
  "ATOMIC_INTRINSICS=1",
  "DEFAULT_AUTOVACUUM",
  "DEFAULT_CACHE_SIZE=-2000",
  "DEFAULT_FILE_FORMAT=4",
  "DEFAULT_FOREIGN_KEYS",
  "DEFAULT_JOURNAL_SIZE_LIMIT=-1",
  "DEFAULT_MEMSTATUS=0",
  "DEFAULT_MMAP_SIZE=0",
  "DEFAULT_PAGE_SIZE=4096",
  "DEFAULT_PCACHE_INITSZ=20",
  "DEFAULT_RECURSIVE_TRIGGERS",
  "DEFAULT_SECTOR_SIZE=4096",
  "DEFAULT_SYNCHRONOUS=2",
  "DEFAULT_WAL_AUTOCHECKPOINT=1000",
  "DEFAULT_WAL_SYNCHRONOUS=2",
  "DEFAULT_WORKER_THREADS=0",
  "DIRECT_OVERFLOW_READ",
  "DQS=0",
  "ENABLE_LOCKING_STYLE=0",
  "ENABLE_MATH_FUNCTIONS",
  "MALLOC_SOFT_LIMIT=1024",
  "MAX_ATTACHED=10",
  "MAX_COLUMN=2000",
  "MAX_COMPOUND_SELECT=500",
  "MAX_DEFAULT_PAGE_SIZE=8192",
  "MAX_EXPR_DEPTH=1000",
  "MAX_FUNCTION_ARG=1000",
  "MAX_LENGTH=1000000000",
  "MAX_LIKE_PATTERN_LENGTH=50000",
  "MAX_MMAP_SIZE=0x1000000000",
  "MAX_PAGE_COUNT=0xfffffffe",
  "MAX_PAGE_SIZE=65536",
  "MAX_SCHEMA=10000000",
  "MAX_SQL_LENGTH=1000000000",
  "MAX_TRIGGER_DEPTH=1000",
  "MAX_VARIABLE_NUMBER=32766",
  "MAX_VDBE_OP=250000000",
  "MAX_WORKER_THREADS=8",
  "MUTEX_PTHREADS",
  "OMIT_DEPRECATED",
  "OMIT_LOAD_EXTENSION",
  "OMIT_SHARED_CACHE",
  "SYSTEM_MALLOC",
  "TEMP_STORE=1",
  "THREADSAFE=2",
]

@Suite struct VersionTests {
  @Test func theSQLiteLinkedIsThePinnedRelease() {
    #expect(String(cString: sqlite3_libversion()) == pinnedVersion)
    #expect(String(cString: sqlite3_sourceid()) == pinnedSourceID)
  }

  @Test func compileOptionsAreTheStatedList() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let reported: [String] = try await db.read { tx in
        try tx.rows("PRAGMA compile_options").map { row in try row["compile_options"] }
      }
      let options = reported.filter { !$0.hasPrefix("COMPILER=") }
      #expect(
        options == statedCompileOptions,
        "reported but not stated: \(options.filter { !statedCompileOptions.contains($0) }); stated but not reported: \(statedCompileOptions.filter { !options.contains($0) })"
      )
    }
  }
}
