import Foundation
import OneDBGate
import OneGate

/// What `gate` runs, from the repository's root.
@main struct Gate {
  static func main() {
    let repository = exitOnError { try Repository(root: FileManager.default.currentDirectoryPath) }
    gateMain(
      test: TestCommand { _ in repository.parts },
      commands: [Command("format") { _, _ in try repository.format() }])
  }
}
