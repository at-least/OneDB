import CSQLite
import Testing

@Suite struct VersionTests {
  @Test func theSQLiteLinkedIsThePinnedRelease() {
    unsafe #expect(String(cString: sqlite3_libversion()) == pinnedVersion)
    unsafe #expect(String(cString: sqlite3_sourceid()) == pinnedSourceID)
  }

  @Test func sqliteIsCompiledOptimizedInADebugBuildToo() {
    #expect(
      csqlite_compiled_optimized() == 1,
      "CSQLite is compiled at -O0: Package.swift's cSettings lost the flag that optimizes it in debug"
    )
  }
}
