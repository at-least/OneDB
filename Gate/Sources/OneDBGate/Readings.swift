import Foundation
import OneGate

// What the gate reads in a file or in a program's output, given as text: no program runs here.

/// The names of a manifest's targets and products and the libraries it links: on macOS's case-insensitive file system
/// a target `Webp` builds libWebp.a among the -L folders, which `-lwebp` then finds instead of a system's libwebp.
public func namesBuilt(manifest: String) -> [String] {
  quoted(after: #"name: ""#, in: manifest) + quoted(after: #"linkedLibrary(""#, in: manifest)
}

/// The libraries a module map links.
public func namesLinked(modulemap: String) -> [String] {
  quoted(after: #"link ""#, in: modulemap)
}

private func quoted(after opening: String, in text: String) -> [String] {
  text.components(separatedBy: opening).dropFirst().compactMap { rest in
    rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
  }
}

/// Each pair of names that differ only by case, as `A and a`.
public func caseClashes(_ names: [String]) -> [String] {
  var seen: [String: String] = [:]
  var clashes: [String] = []
  for name in Set(names).sorted() {
    if let first = seen[name.lowercased()] {
      clashes.append("\(first) and \(name)")
    } else {
      seen[name.lowercased()] = name
    }
  }
  return clashes
}

/// The lines of `text` that `holds` takes, each as `<file>:<line>: <text>`.
public func lines(of text: String, file: String, holding holds: (Substring) -> Bool) -> [String] {
  text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap {
    holds($0.element) ? "\(file):\($0.offset + 1): \($0.element)" : nil
  }
}

/// A test that needs an internal is a unit test.
public func needsAnInternal(_ line: Substring) -> Bool {
  line.contains("@testable") || line.contains("import CSQLite")
}

/// The one unsafeFlags Package.swift may hold: -O2 for debug, which SwiftPM and Xcode were seen to build in a package
/// taken by version.
public let allowedUnsafeFlags = #".unsafeFlags(["-O2"], .when(configuration: .debug))"#

public func holdsAnotherUnsafeFlag(_ line: Substring) -> Bool {
  line.contains("unsafeFlags") && !line.contains(allowedUnsafeFlags)
}

/// A test forces its order and bounds its wait through TestSupport.
public func waitsUnbounded(_ line: Substring) -> Bool {
  line.contains("sleep") || line.contains(".wait()") || line.contains("waitUntilExit")
}

/// The SHA-256 NOTICE notes for the vendored file named, from its line `  <name> SHA-256 <hex>`.
public func notedSHA256(notice: String, file name: String) -> String? {
  let prefix = "  \(name) SHA-256 "
  return notice.split(separator: "\n").first { $0.hasPrefix(prefix) }.map {
    String($0.dropFirst(prefix.count))
  }
}

/// The Swift settings every target but those of C alone is built with, as `swift package dump-package` prints them:
/// a later one can turn a check off again (.treatWarning("StrictMemorySafety", as: .warning)).
let strictSettings = [
  #"{"treatAllWarnings":{"_0":"error"}}"#, #"{"enableUpcomingFeature":{"_0":"ExistentialAny"}}"#,
  #"{"enableUpcomingFeature":{"_0":"MemberImportVisibility"}}"#,
  #"{"enableUpcomingFeature":{"_0":"InternalImportsByDefault"}}"#, #"{"strictMemorySafety":{}}"#,
]

/// The targets of C alone, built with no Swift setting.
let targetsOfC: Set<String> = ["CSQLite", "sqlite3"]

/// Each target of the package `dump` describes that is built with other Swift settings than `strict`'s, as why.
public func targetsOffStrict(dump: String) throws -> [String] {
  guard let package = try JSONSerialization.jsonObject(with: Data(dump.utf8)) as? [String: Any],
    let targets = package["targets"] as? [[String: Any]]
  else { throw Refused("swift package dump-package printed no targets: \(dump.prefix(200))") }
  return try targets.compactMap { target in
    let name = target["name"] as? String ?? "?"
    guard !targetsOfC.contains(name) else { return nil }
    let given = (target["settings"] as? [[String: Any]] ?? []).filter {
      $0["tool"] as? String == "swift"
    }
    let kinds = try given.map { setting in
      String(
        decoding: try JSONSerialization.data(
          withJSONObject: setting["kind"] ?? [:], options: [.sortedKeys, .withoutEscapingSlashes]),
        as: UTF8.self)
    }
    guard kinds != strictSettings || given.contains(where: { $0["condition"] != nil }) else {
      return nil
    }
    return "target \(name) is built with [\(kinds.joined(separator: ", "))]"
  }
}

/// The upstream check's own test: asked of 3.43.0, a release OSV knows affected, it ends with 1 and names
/// CVE-2023-7104 among what OSV knows.
public func upstreamCheckFoundTheKnown(status: Int32, output: String) -> Bool {
  status == 1
    && output.split(separator: "\n").contains {
      $0.contains("affecting this commit: ") && $0.contains("CVE-2023-7104")
    }
}

/// The tests swift-testing's output says started and does not say ended (passed, failed or skipped): in a run that hung,
/// those that wait; in one that crashed, those running when it did.
public func testsStartedAndNotEnded(_ output: String) -> [String] {
  var started: [String] = []
  var ended: Set<String> = []
  for line in output.split(separator: "\n") {
    guard let test = line.range(of: " Test ") else { continue }
    let rest = line[test.upperBound...]
    if let mark = rest.range(of: " started.", options: .backwards), mark.upperBound == rest.endIndex
    {
      started.append(String(rest[..<mark.lowerBound]))
    } else if let mark = [" passed after ", " failed after ", " skipped"].lazy.compactMap({
      rest.range(of: $0)
    }).first {
      ended.insert(String(rest[..<mark.lowerBound]))
    }
  }
  return started.filter { !ended.contains($0) }
}
