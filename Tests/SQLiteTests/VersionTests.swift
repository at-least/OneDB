import CSQLite
import SQLite
import Testing

@Suite struct VersionTests {
  @Test func theSQLiteLinkedIsThePinnedRelease() {
    #expect(String(cString: sqlite3_libversion()) == pinnedVersion)
    #expect(String(cString: sqlite3_sourceid()) == pinnedSourceID)
  }
}
