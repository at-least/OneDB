import Foundation
import OneGate

/// The checkout the gate runs in, the folder gate runs it from.
public struct Repository: Sendable {
  public let root: String

  public init(root: String) throws {
    guard FileManager.default.fileExists(atPath: "\(root)/Gate/Package.swift") else {
      throw Refused(
        "\(root) holds no Gate/Package.swift, so it is not the root of OneSQLite's checkout: run gate test inside that "
          + "checkout")
    }
    self.root = root
  }

  func path(_ relative: String) -> String { "\(root)/\(relative)" }

  func text(_ relative: String) throws -> String {
    do {
      return try String(contentsOfFile: path(relative), encoding: .utf8)
    } catch {
      throw Refused(
        "\(relative) cannot be read: \(error)\nwhen it is missing, restore it with git checkout HEAD -- \(relative); "
          + "any other fault is in the error's words above")
    }
  }

  /// Refuses the Swift files under `folders` when `holds` takes a line of theirs: names each such line, then says `fix`.
  func refuseLines(under folders: [String], holding holds: (Substring) -> Bool, fix: String) throws
  {
    let found = try files(under: folders, endingIn: ".swift", repository: root).flatMap {
      lines(of: try text($0), file: $0, holding: holds)
    }
    guard found.isEmpty else { throw Refused("\(found.joined(separator: "\n"))\n\(fix)") }
  }

  /// The checks, in their order: each ends the gate when it fails.
  public var checks: [(name: String, work: @Sendable () throws -> Void)] {
    [
      ("names", refuseNamesThatDifferByCase),
      ("boundary", refuseInternalsInAcceptanceTests), ("manifest", refuseOtherUnsafeFlags),
      ("vendored", refuseVendoredFilesOtherThanNoted),
      ("waits", refuseSleepsAndUnboundedWaitsInTests), ("build", build),
    ]
  }

  public func refuseNamesThatDifferByCase() throws {
    let modulemaps = try files(under: ["Sources"], endingIn: "module.modulemap", repository: root)
    let names =
      namesBuiltAndLinked(manifest: try text("Package.swift"))
      + (try modulemaps.flatMap { namesLinked(modulemap: try text($0)) })
    let clashes = caseClashes(names)
    guard clashes.isEmpty else {
      throw Refused(
        "\(clashes.joined(separator: ", ")) differ only by case, which macOS's file system takes as one name. "
          + "They are written as name: \"…\" or linkedLibrary(\"…\") in Package.swift, or as link \"…\" in a "
          + "module.modulemap under Sources. Rename the one that is OneSQLite's own target or product, in "
          + "Package.swift: a system library keeps its name"
      )
    }
  }

  public func refuseInternalsInAcceptanceTests() throws {
    try refuseLines(
      under: ["Tests/OneSQLiteAcceptanceTests", "Tests/TestSupport"], holding: needsAnInternal,
      fix:
        "each line above imports OneSQLite's internals (@testable) or SQLite's C API (CSQLite), which only a unit test "
        + "may: move the test, or the TestSupport helper, that needs the import to Tests/OneSQLiteTests, or write it "
        + "with OneSQLite's public API and delete the import")
  }

  public func refuseOtherUnsafeFlags() throws {
    let found = lines(
      of: try text("Package.swift"), file: "Package.swift", holding: holdsAnotherUnsafeFlag)
    guard found.isEmpty else {
      throw Refused(
        "\(found.joined(separator: "\n"))\nthe one unsafeFlags in Package.swift is \(allowedUnsafeFlags), which "
          + "SwiftPM and Xcode were seen to build in a package taken by version; no other was: delete the flag, or "
          + "state it by a setting of SwiftPM's that is no unsafeFlags (.define, .enableUpcomingFeature)"
      )
    }
  }

  static let vendoredFiles = [
    "Sources/CSQLite/sqlite3.c", "Sources/CSQLite/include/sqlite3.h", "Sources/sqlite3/shell.c",
  ]

  public func refuseVendoredFilesOtherThanNoted() throws {
    let notice = try text("NOTICE")
    let differ = try Self.vendoredFiles.compactMap { file -> String? in
      let name = (file as NSString).lastPathComponent
      // openssl, which macOS and Linux both carry
      let digest = try passing(
        ["openssl", "dgst", "-sha256", "-r", path(file)],
        fix:
          "when the file is missing, restore it with git checkout HEAD -- \(file); any other fault is in "
          + "openssl's words above")
      let got = String(digest.prefix { $0 != " " })
      guard let noted = notedSHA256(notice: notice, file: name) else {
        return
          "\(file) has SHA-256 \(got), and NOTICE has no line \"  \(name) SHA-256 <hex>\" to compare it with"
      }
      return got == noted ? nil : "\(file) has SHA-256 \(got), NOTICE says \(noted)"
    }
    guard differ.isEmpty else {
      throw Refused(
        "\(differ.joined(separator: "\n"))\nthese files and NOTICE's lines on them are written by "
          + "scripts/update-sqlite.sh alone: restore them as committed with git checkout HEAD -- NOTICE "
          + "\(Self.vendoredFiles.joined(separator: " ")), or run scripts/update-sqlite.sh, which takes SQLite's "
          + "newest release and writes them all")
    }
  }

  /// Said in the refusals of a test that waits.
  private static let boundedWaits = "TestSupport (Latch, until, waitOffPool, waitFor)"

  public func refuseSleepsAndUnboundedWaitsInTests() throws {
    try refuseLines(
      under: ["Tests"], holding: sleepsOrWaitsUnbounded,
      fix:
        "a test forces its order and bounds its wait: use \(Self.boundedWaits), each of which throws when patience "
        + "runs out; a Process is waited for through its terminationHandler"
    )
  }

  /// Bounded, as SwiftPM waits without end for another process that holds the build folder's lock.
  public func build() throws {
    try passing(
      ["swift", "build", "--build-tests"], in: root, stoppingAfter: 900,
      fix:
        "mend the errors swift build printed above; when it was stopped past its bound and printed none, another "
        + "swift process holds the lock of .build: let it end, or end it, and run gate test again")
  }

  /// Bounds the listing of the tests and their run, each.
  private static let testSeconds = 300

  /// `swift test`, already built: each test target's tests, as `swift test list` counts them, ran and passed. Bounded,
  /// as a thread blocked for good is ended by no time limit of a test's own.
  public func runTests() throws -> [String: Int] {
    let counts = try swiftTests(package: root, stoppingAfter: Self.testSeconds)
    let (end, output) = try attempt(
      ["swift", "test", "--skip-build"], in: root, stoppingAfter: Self.testSeconds)
    do {
      try refuseSwiftTestsOtherThan(counts, end: end, output: output)
    } catch let refused as Refused where end == .stopped(after: Self.testSeconds) {
      throw Refused(
        "\(refused)\na test that waits does so through \(Self.boundedWaits), bounded by patience: "
          + "give such a wait to each test named above as started and not ended")
    }
    return counts
  }

  public func refuseUpstreamCheckThatMissesAKnownVulnerability() throws {
    let (end, output) = try attempt(["scripts/upstream-check.sh", "3.43.0"], in: root)
    guard case .exited(let status) = end, upstreamCheckFoundTheKnown(status: status, output: output)
    else {
      throw Refused(
        "\(output)\nscripts/upstream-check.sh 3.43.0 ended with \(end), wanted exit status 1 with CVE-2023-7104 "
          + "among what OSV knows affecting that commit: after exit status 2 a source did not answer, named above: "
          + "run gate test again once it does; after any other end mend scripts/upstream-check.sh")
    }
  }

  /// What scripts/upstream-check.sh says of the release carried, a newer one and what OSV knows, whatever its end; an
  /// end the script does not give of its own is a line more.
  public func upstreamNews() throws -> [String] {
    let (end, output) = try attempt(["scripts/upstream-check.sh"], in: root)
    let said = output.split(separator: "\n").map(String.init)
    if [.exited(0), .exited(1), .exited(2)].contains(end) { return said }
    return said + [
      "scripts/upstream-check.sh ended with \(end), wanted exit status 0, 1 or 2, so what it says is not whole: run "
        + "it by hand and mend it"
    ]
  }
}
