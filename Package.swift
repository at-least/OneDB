// swift-tools-version: 6.4
// SQLite for Swift, carried as source (CSwiftSQLite: the amalgamation of a release, vendored by scripts/update-sqlite.sh
// and built by SwiftPM, no system library), under a small synchronous API (SwiftSQLite). No target or product is named
// as another or as a linked library but for case (scripts/names-check.sh): on macOS's case-insensitive file system a
// target's own lib<Name>.a is what `-l<name>` finds.
import PackageDescription

let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
  name: "swift-sqlite",
  // as muse's app and server: macOS 26 and iOS 26
  platforms: [.macOS("26.0"), .iOS("26.0")],
  products: [.library(name: "SwiftSQLite", targets: ["SwiftSQLite"])],
  targets: [
    // why each define is set is beside it; the test `compileOptionsAreTheStatedList` pins what SQLite reports of them
    .target(
      name: "CSwiftSQLite",
      cSettings: [
        // each connection is used by one thread at a time (SwiftSQLite's thread per connection): no mutex per call
        .define("SQLITE_THREADSAFE", to: "2"),
        // a double-quoted string is an identifier, never a string literal: a misspelt column is an error
        .define("SQLITE_DQS", to: "0"),
        // every connection enforces foreign keys and syncs each commit: the one place that sets them
        .define("SQLITE_DEFAULT_FOREIGN_KEYS", to: "1"),
        .define("SQLITE_DEFAULT_SYNCHRONOUS", to: "2"),
        .define("SQLITE_DEFAULT_WAL_SYNCHRONOUS", to: "2"),
        // sqrt, log, pow and the rest: SQL may call them
        .define("SQLITE_ENABLE_MATH_FUNCTIONS"),
        // what no caller may reach: deprecated interfaces, loadable extensions, shared cache (URI filenames stay off
        // as SQLite's default leaves them, SQLITE_USE_URI undefined: defining it 0 would make compile_options say
        // "USE_URI"; no connection is opened with SQLITE_OPEN_URI)
        .define("SQLITE_OMIT_DEPRECATED"),
        .define("SQLITE_OMIT_LOAD_EXTENSION"),
        .define("SQLITE_OMIT_SHARED_CACHE"),
        // no allocation statistics: SQLite's own recommendation, a lock fewer per malloc
        .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
        // POSIX advisory locks on every platform (Apple's default would pick a style by file system)
        .define("SQLITE_ENABLE_LOCKING_STYLE", to: "0"),
        .define("NDEBUG", .when(configuration: .release)),
      ],
      // the math functions call libm, which glibc keeps apart
      linkerSettings: [.linkedLibrary("m", .when(platforms: [.linux]))]),
    .target(name: "SwiftSQLite", dependencies: ["CSwiftSQLite"], swiftSettings: strict),
    // a child the crash test starts and kills mid-transaction
    .executableTarget(
      name: "SQLiteCrashChild", dependencies: ["SwiftSQLite"], swiftSettings: strict),
    .testTarget(
      name: "SwiftSQLiteTests", dependencies: ["SwiftSQLite", "CSwiftSQLite"],
      resources: [.copy("Goldens")],
      swiftSettings: strict),
  ]
)
