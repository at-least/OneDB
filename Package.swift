// swift-tools-version: 6.4
import PackageDescription

let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
  name: "OneDB",
  platforms: [.macOS("15.0"), .iOS("26.0")],
  products: [.library(name: "OneDB", targets: ["OneDB"])],
  targets: [
    .target(
      name: "CSQLite",
      cSettings: [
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
      ]),
    .target(name: "OneDB", dependencies: ["CSQLite"], swiftSettings: strict),
    .executableTarget(
      name: "OneDBCrashChild", dependencies: ["OneDB"], swiftSettings: strict),
    .target(
      name: "TestSupport", dependencies: ["OneDB"], path: "Tests/TestSupport",
      resources: [.copy("Goldens")],
      swiftSettings: strict),
    .testTarget(
      name: "OneDBAcceptanceTests", dependencies: ["OneDB", "TestSupport"],
      swiftSettings: strict),
    .testTarget(
      name: "OneDBTests", dependencies: ["OneDB", "CSQLite", "TestSupport"],
      swiftSettings: strict),
  ]
)
