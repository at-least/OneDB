// swift-tools-version: 6.2
// The gate `make test` runs, and the rewrite `make format` makes. Its own package: an app that takes OneDB resolves
// neither OneGate nor this.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let package = Package(
  name: "onedb-gate",
  platforms: [.macOS(.v26)],
  dependencies: [
    .package(url: "https://github.com/newlix/OneGate.git", exact: "0.10.0")
  ],
  targets: [
    .target(name: "OneDBGate", dependencies: ["OneGate"], swiftSettings: strict),
    .executableTarget(name: "gate", dependencies: ["OneDBGate", "OneGate"], swiftSettings: strict),
    .testTarget(name: "OneDBGateTests", dependencies: ["OneDBGate"], swiftSettings: strict),
  ]
)
