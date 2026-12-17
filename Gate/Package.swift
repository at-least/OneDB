// swift-tools-version: 6.2
// The gate `gate test` runs. Its own package: an app that takes OneSQLite resolves neither OneGate nor this.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let package = Package(
  name: "onesqlite-gate",
  platforms: [.macOS(.v26)],
  dependencies: [
    .package(url: "https://github.com/at-least/OneGate.git", exact: "0.27.0")
  ],
  targets: [
    .target(name: "OneSQLiteGate", dependencies: ["OneGate"], swiftSettings: strict),
    .executableTarget(
      name: "gate", dependencies: ["OneSQLiteGate", "OneGate"], swiftSettings: strict),
    .testTarget(name: "OneSQLiteGateTests", dependencies: ["OneSQLiteGate"], swiftSettings: strict),
  ]
)
