// swift-tools-version: 6.4
// SQLite for Swift, carried as source (CSQLite: the amalgamation of a release, vendored by scripts/update-sqlite.sh
// and built by SwiftPM, no system library), under a small synchronous API (the SQLite target). No target or product is named
// as another or as a linked library but for case (scripts/names-check.sh): on macOS's case-insensitive file system a
// target's own lib<Name>.a is what `-l<name>` finds.
import PackageDescription

let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
  name: "swift-sqlite",
  platforms: [.macOS("26.0"), .iOS("26.0")],
  products: [.library(name: "SQLite", targets: ["SQLite"])],
  targets: [
    // why each define is set is beside it; the test `compileOptionsAreTheStatedList` pins what SQLite reports of them
    .target(
      name: "CSQLite",
      cSettings: [
        // each connection is used by one thread at a time (the SQLite target keeps a thread per connection): no mutex per call
        .define("SQLITE_THREADSAFE", to: "2"),
        // a double-quoted string is an identifier, never a string literal: a misspelt column is an error
        .define("SQLITE_DQS", to: "0"),
        // every connection enforces foreign keys: the one place that sets it (each commit is synced by SQLite's own
        // default, FULL; the test `eachConnectionIsConfiguredAsStated` pins both)
        .define("SQLITE_DEFAULT_FOREIGN_KEYS", to: "1"),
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
      ]),
    .target(name: "SQLite", dependencies: ["CSQLite"], swiftSettings: strict),
    // a child the crash test starts and kills mid-transaction
    .executableTarget(
      name: "SQLiteCrashChild", dependencies: ["SQLite"], swiftSettings: strict),
    // what both test targets share, through the public API alone
    .target(
      name: "TestSupport", dependencies: ["SQLite"], path: "Tests/TestSupport",
      swiftSettings: strict),
    // acceptance: in and out through the public API alone (`import SQLite`, so the compiler refuses an internal)
    .testTarget(
      name: "SQLiteAcceptanceTests", dependencies: ["SQLite", "TestSupport"],
      swiftSettings: strict),
    // unit: what needs an internal (`@testable import SQLite`) or SQLite's C API
    .testTarget(
      name: "SQLiteTests", dependencies: ["SQLite", "CSQLite", "TestSupport"],
      resources: [.copy("Goldens")],
      swiftSettings: strict),
  ]
)
