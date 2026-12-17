// swift-tools-version: 6.4
import PackageDescription

// every check the compiler has that no target needs to be without
let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error), .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

/// The same for the library and the program, whose own code asks which parts SQLite was built without.
let sqlite: [CSetting] = [
  // no mutex per call: each connection is used by one thread at a time
  .define("SQLITE_THREADSAFE", to: "2"),
  // a double-quoted string is an identifier, never a string literal: a misspelt column is an error
  .define("SQLITE_DQS", to: "0"),
  // no SQLITE_DEFAULT_SYNCHRONOUS: SQLite's own default, FULL, syncs each commit
  .define("SQLITE_DEFAULT_FOREIGN_KEYS", to: "1"),
  // SQLITE_USE_URI stays undefined, which leaves URI filenames off: defined 0, compile_options says "USE_URI"
  .define("SQLITE_OMIT_DEPRECATED"),
  .define("SQLITE_OMIT_LOAD_EXTENSION"),
  .define("SQLITE_OMIT_SHARED_CACHE"),
  // full-text search (CREATE VIRTUAL TABLE … USING fts5), which the amalgamation leaves out unless asked
  .define("SQLITE_ENABLE_FTS5"),
  // no allocation statistics: SQLite's own recommendation, a lock fewer per malloc
  .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
  // without it a deleted row's bytes stay in the file's pages, where a program reading the file finds them
  .define("SQLITE_SECURE_DELETE"),
  // POSIX advisory locks on every platform (Apple's default would pick a style by file system)
  .define("SQLITE_ENABLE_LOCKING_STYLE", to: "0"),
  .define("NDEBUG", .when(configuration: .release)),
  // SwiftPM compiles C at -O0 in a debug build, paid on every statement of an app's tests; no define or pragma
  // makes clang optimize one file, and SwiftPM and Xcode build a dependency pinned by tag that carries the flag
  .unsafeFlags(["-O2"], .when(configuration: .debug)),
]

let package = Package(
  name: "OneSQLite",
  platforms: [.macOS("15.0"), .iOS("26.0")],
  products: [.library(name: "OneSQLite", targets: ["OneSQLite"])],
  targets: [
    .target(name: "CSQLite", cSettings: sqlite),
    // SQLite's own command-line program over the same SQLite: another build of it may choose another plan
    .executableTarget(
      name: "sqlite3", dependencies: ["CSQLite"],
      // iOS has no system(), and the package's own scheme builds every target there
      cSettings: sqlite + [.define("SQLITE_NOHAVE_SYSTEM", .when(platforms: [.iOS]))],
      // C's math library: a Swift program is linked with it, a C one only where asked
      linkerSettings: [.linkedLibrary("m", .when(platforms: [.linux]))]),
    .target(
      name: "OneSQLite", dependencies: ["CSQLite"],
      swiftSettings: strict + [.treatWarning("ExplicitSendable", as: .error)]),
    .executableTarget(
      name: "OneSQLiteCrashChild", dependencies: ["OneSQLite"], swiftSettings: strict),
    .target(
      name: "TestSupport", dependencies: ["OneSQLite"], path: "Tests/TestSupport",
      resources: [.copy("Goldens")],
      swiftSettings: strict),
    .testTarget(
      name: "OneSQLiteAcceptanceTests", dependencies: ["OneSQLite", "TestSupport"],
      swiftSettings: strict),
    .testTarget(
      name: "OneSQLiteTests", dependencies: ["OneSQLite", "CSQLite", "TestSupport"],
      swiftSettings: strict),
  ]
)
