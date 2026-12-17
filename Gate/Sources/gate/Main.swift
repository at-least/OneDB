import Foundation
import OneGate
import OneSQLiteGate

/// What `gate` runs, from the repository's root.
@main struct Gate {
  static func main() {
    let repository = exitOnError { try Repository(root: FileManager.default.currentDirectoryPath) }
    gateMain(on: [.linux, .macOS], test: TestCommand { _ in repository.parts })
  }
}
