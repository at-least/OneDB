import Foundation
import OneGate

// What the gate reads in a file or in a program's output, given as text: no program runs here.

/// The names a manifest gives (its package, targets and products) and the libraries it links, which must not differ by
/// case alone: on macOS's case-insensitive file system a target `Webp` builds libWebp.a among the -L folders, which
/// `-lwebp` then finds instead of a system's libwebp.
public func namesBuiltAndLinked(manifest: String) -> [String] {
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

/// Whether the line imports what only a unit test may: OneSQLite's internals, or SQLite's C API.
public func needsAnInternal(_ line: Substring) -> Bool {
  line.contains("@testable") || line.contains("import CSQLite")
}

/// The one unsafeFlags Package.swift may hold: -O2 for debug, which SwiftPM and Xcode were seen to build in a package
/// taken by version.
public let allowedUnsafeFlags = #".unsafeFlags(["-O2"], .when(configuration: .debug))"#

/// Whether the line names unsafeFlags other than `allowedUnsafeFlags`, in a comment too.
public func holdsAnotherUnsafeFlag(_ line: Substring) -> Bool {
  line.contains("unsafeFlags") && !line.contains(allowedUnsafeFlags)
}

/// Whether the line holds a sleep, or a wait that no time bounds, read by substring: a comment or a string that holds
/// the word is taken too. A test forces its order and bounds its wait through TestSupport instead.
public func sleepsOrWaitsUnbounded(_ line: Substring) -> Bool {
  line.contains("sleep") || line.contains(".wait()") || line.contains("waitUntilExit")
}

/// The SHA-256 NOTICE notes for the vendored file named, from its line `  <name> SHA-256 <hex>`.
public func notedSHA256(notice: String, file name: String) -> String? {
  let prefix = "  \(name) SHA-256 "
  return notice.split(separator: "\n").first { $0.hasPrefix(prefix) }.map {
    String($0.dropFirst(prefix.count))
  }
}

/// Whether scripts/upstream-check.sh, asked of 3.43.0, a release OSV knows affected, ended with 1 and named
/// CVE-2023-7104 among what OSV knows: the script's own test.
public func upstreamCheckFoundTheKnown(status: Int32, output: String) -> Bool {
  status == 1
    && output.split(separator: "\n").contains {
      $0.contains("affecting this commit: ") && $0.contains("CVE-2023-7104")
    }
}
