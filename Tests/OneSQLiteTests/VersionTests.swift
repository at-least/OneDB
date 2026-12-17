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
      "CSQLite is compiled at -O0, want it optimized in a debug build too: the cSettings of target CSQLite in Package.swift need .unsafeFlags([\"-O2\"], .when(configuration: .debug))"
    )
  }
}
