import CSQLite
import OneDB
import Testing

@Suite struct VersionTests {
  @Test func theSQLiteLinkedIsThePinnedRelease() {
    #expect(String(cString: sqlite3_libversion()) == pinnedVersion)
    #expect(String(cString: sqlite3_sourceid()) == pinnedSourceID)
  }

  /// The tests are a debug build, where SwiftPM compiles C at -O0 unless the target says otherwise: an app's debug
  /// build and its tests would run SQLite unoptimized.
  @Test func sqliteIsCompiledOptimizedInADebugBuildToo() {
    #expect(
      csqlite_compiled_optimized() == 1,
      "CSQLite is compiled at -O0: Package.swift's cSettings lost the flag that optimizes it in debug"
    )
  }
}
