import Foundation
import OneGate

/// The checkout the gate runs in, the folder make runs it from.
public struct Repository: Sendable {
  public let root: String

  public init(root: String) throws {
    guard FileManager.default.fileExists(atPath: "\(root)/Gate/Package.swift") else {
      throw Refused("\(root) is not OneDB's checkout: run the gate from its root, by make")
    }
    self.root = root
  }

  func path(_ relative: String) -> String { "\(root)/\(relative)" }

  func text(_ relative: String) throws -> String {
    try String(contentsOfFile: path(relative), encoding: .utf8)
  }

  /// The files under each folder given (or the file itself) whose name ends in `suffix`, as paths from the root,
  /// sorted. A path given that does not exist is refused: a moved folder would
  /// otherwise go unchecked.
  func files(under folders: [String], endingIn suffix: String) throws -> [String] {
    var found: [String] = []
    for folder in folders {
      guard FileManager.default.fileExists(atPath: path(folder)) else {
        throw Refused("\(folder) does not exist: give the gate the path it moved to")
      }
      if folder.hasSuffix(suffix) {
        found.append(folder)
        continue
      }
      let walk = FileManager.default.enumerator(atPath: path(folder))
      while let name = walk?.nextObject() as? String {
        if name.hasSuffix(suffix) { found.append("\(folder)/\(name)") }
      }
    }
    return found.sorted()
  }

  /// Every Swift file of the repository's: none is generated.
  var swiftFiles: [String] {
    get throws {
      try files(
        under: [
          "Package.swift", "Sources", "Tests", "Gate/Package.swift", "Gate/Sources", "Gate/Tests",
        ],
        endingIn: ".swift")
    }
  }

  /// The lines of the Swift files under `folders` that `holds` takes, refused with `fix` when there is one.
  func refuseLines(under folders: [String], holding holds: (Substring) -> Bool, fix: String) throws
  {
    let found = try files(under: folders, endingIn: ".swift").flatMap {
      lines(of: try text($0), file: $0, holding: holds)
    }
    guard found.isEmpty else { throw Refused("\(found.joined(separator: "\n"))\n\(fix)") }
  }

  /// The checks, in their order: each ends the gate when it fails.
  public var checks: [(name: String, work: @Sendable () throws -> Void)] {
    [
      ("format", refuseLayoutOtherThanSwiftFormats), ("names", refuseNamesThatDifferByCase),
      ("boundary", refuseInternalsInAcceptanceTests), ("manifest", refuseOtherUnsafeFlags),
      ("settings", refuseTargetsOffStrict), ("vendored", refuseVendoredFilesOtherThanNoted),
      ("waits", refuseUnboundedWaitsInTests), ("build", build),
    ]
  }

  public func refuseLayoutOtherThanSwiftFormats() throws {
    try refuseFilesSwiftFormatWouldChange(swiftFiles.map(path), fix: "make format rewrites it")
  }

  /// Rewrites the layout of every Swift file.
  public func format() throws {
    try rewriteBySwiftFormat(swiftFiles.map(path))
  }

  public func refuseNamesThatDifferByCase() throws {
    let modulemaps = try files(under: ["Sources"], endingIn: "module.modulemap")
    let names =
      namesBuilt(manifest: try text("Package.swift"))
      + (try modulemaps.flatMap { namesLinked(modulemap: try text($0)) })
    let clashes = caseClashes(names)
    guard clashes.isEmpty else {
      throw Refused(
        "\(clashes.joined(separator: ", ")) differ only by case, which macOS's file system takes as one name: "
          + "rename the target or product")
    }
  }

  public func refuseInternalsInAcceptanceTests() throws {
    try refuseLines(
      under: ["Tests/OneDBAcceptanceTests", "Tests/TestSupport"], holding: needsAnInternal,
      fix: "a test that needs an internal is a unit test: move it to Tests/OneDBTests")
  }

  public func refuseOtherUnsafeFlags() throws {
    let found = lines(
      of: try text("Package.swift"), file: "Package.swift", holding: holdsAnotherUnsafeFlag)
    guard found.isEmpty else {
      throw Refused(
        "\(found.joined(separator: "\n"))\nthe one unsafeFlags in Package.swift is \(allowedUnsafeFlags), which "
          + "SwiftPM and Xcode were seen to build in a package taken by version; no other was: state the setting "
          + "another way")
    }
  }

  /// OneDB's package and the gate's own.
  public func refuseTargetsOffStrict() throws {
    let off = try ["", "Gate"].flatMap { package in
      let ran = try bounded(["swift", "package", "dump-package"], in: path(package), seconds: 120)
      guard ran.end == .exited(0) else {
        throw Refused(
          "\(ran.output)\n\(ran.errors)\nswift package dump-package in \(package.isEmpty ? "." : package) "
            + "\(ran.end.map { "ended with \($0)" } ?? "ran past its bound of 120s"): mend its manifest"
        )
      }
      return try targetsOffStrict(dump: ran.output).map {
        "\(package.isEmpty ? "." : package): \($0)"
      }
    }
    guard off.isEmpty else {
      throw Refused(
        "\(off.joined(separator: "\n"))\ngive each swiftSettings: strict, with nothing beside it and its five "
          + "checks whole")
    }
  }

  public func refuseVendoredFilesOtherThanNoted() throws {
    let notice = try text("NOTICE")
    let differ = try [
      "Sources/CSQLite/sqlite3.c", "Sources/CSQLite/include/sqlite3.h", "Sources/sqlite3/shell.c",
    ].compactMap { file -> String? in
      let noted = notedSHA256(notice: notice, file: (file as NSString).lastPathComponent)
      // openssl, which macOS and Linux both carry
      let digest = try passing(
        ["openssl", "dgst", "-sha256", "-r", path(file)], fix: "mend what openssl says above")
      let got = String(digest.prefix { $0 != " " })
      return got == noted ? nil : "\(file) has SHA-256 \(got), NOTICE says \(noted ?? "nothing")"
    }
    guard differ.isEmpty else {
      throw Refused(
        "\(differ.joined(separator: "\n"))\nthe files are written by scripts/update-sqlite.sh alone: restore them "
          + "with git checkout, or run that script")
    }
  }

  public func refuseUnboundedWaitsInTests() throws {
    try refuseLines(
      under: ["Tests"], holding: waitsUnbounded,
      fix:
        "a test forces its order and bounds its wait: use TestSupport (Latch, until, offPool, waitFor), each of "
        + "which throws when patience runs out; a Process is waited for through its terminationHandler"
    )
  }

  /// Bounded, as SwiftPM waits without end for another process that holds the build folder's lock.
  public func build() throws {
    let ran = try bounded(["swift", "build", "--build-tests"], in: root, seconds: 900)
    guard ran.end == .exited(0) else {
      let printed = why(ran.output + ran.errors)
      throw Refused(
        "\(printed)\nswift build --build-tests "
          + "\(ran.end.map { "ended with \($0)" } ?? "ran past its bound of 900s"): mend the build's errors above"
      )
    }
  }

  /// `swift test`, already built: each test target's tests, as `swift test list` counts them, ran and passed. Bounded,
  /// as a thread blocked for good is ended by no time limit of a test's own; a run that hangs or crashes names the
  /// tests it started and did not end.
  public func runTests() throws -> [String: Int] {
    let counts = try swiftTests(package: root)
    let ran = try bounded(["swift", "test", "--skip-build"], in: root, seconds: 300)
    let printed = ran.output + ran.errors
    let unended = testsStartedAndNotEnded(printed)
    let named =
      unended.isEmpty ? "" : "\nthe tests started and not ended: \(unended.joined(separator: ", "))"
    guard let end = ran.end else {
      let last = printed.split(separator: "\n", omittingEmptySubsequences: false).suffix(30)
      throw Refused(
        "\(last.joined(separator: "\n"))\nswift test ran past its bound of 300s\(named): a test that waits does "
          + "so through TestSupport (waitFor, until, offPool, Latch), bounded by patience")
    }
    do {
      try refuseSwiftTestsOtherThan(counts, end: end, output: printed)
    } catch let refused as Refused where !unended.isEmpty {
      throw Refused("\(refused)\(named)")
    }
    return counts
  }

  /// What the program printed and its errors, apart, and how it ended: nil when it ran past `seconds`, and the gate
  /// ended it with its group.
  func bounded(_ words: [String], in folder: String, seconds: Int) throws -> (
    end: End?, output: String, errors: String
  ) {
    try inFolder { scratch in
      let output = "\(scratch)/output"
      let errors = "\(scratch)/errors"
      let waited = try Running(words, in: folder, output: output, errors: errors).wait(
        upTo: Double(seconds))
      let end: End?
      switch consume waited {
      case .ended(let ended): end = ended
      case .running(let running):
        endWithItsGroup(running)
        end = nil
      }
      return (end, try printed(output), try printed(errors))
    }
  }

  public func upstreamCheckFindsAKnownVulnerability() throws {
    let (end, output) = try attempt(["scripts/upstream-check.sh", "3.43.0"], in: root)
    guard case .exited(let status) = end, upstreamCheckFoundTheKnown(status: status, output: output)
    else {
      throw Refused(
        "\(output)\nscripts/upstream-check.sh 3.43.0 ended with \(end), wanted exit status 1 with CVE-2023-7104 "
          + "among what OSV knows affecting that commit: mend the script, or the network it asks")
    }
  }

  /// What scripts/upstream-check.sh says of the release carried, whatever its end: a newer one, what OSV knows.
  public func upstreamNews() throws -> [String] {
    try attempt(["scripts/upstream-check.sh"], in: root).text.split(separator: "\n").map(
      String.init)
  }
}

/// A file a program wrote, or nothing when it wrote none.
private func printed(_ file: String) throws -> String {
  FileManager.default.fileExists(atPath: file)
    ? try String(contentsOfFile: file, encoding: .utf8) : ""
}

/// A running program given up: its deinit ends it with every process of its group, and waits for it.
private func endWithItsGroup(_ running: consuming Running) {}
