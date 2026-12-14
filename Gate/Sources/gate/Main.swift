import Foundation
import OneDBGate
import OneGate

/// What the Makefile's targets run, from the repository's root.
@main struct Gate {
  static func main() {
    let repository = exitOnError { try Repository(root: FileManager.default.currentDirectoryPath) }
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["format"] {
      exitOnError { try repository.format() }
      return
    }
    let run = exitOnError { try Run.asked(by: arguments, gate: "Gate") }
    exit(runGate(repository.parts, repository: repository.root, run: run))
  }
}
