// The SQLite linked is the one vendored, built with the options Package.swift states.
import CSQLite
import SQLite
import Testing

@Suite struct VersionTests {
  @Test func theSQLiteLinkedIsThePinnedRelease() {
    #expect(String(cString: sqlite3_libversion()) == pinnedVersion)
    #expect(String(cString: sqlite3_sourceid()) == pinnedSourceID)
  }
}
