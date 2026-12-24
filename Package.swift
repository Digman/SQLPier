// swift-tools-version: 5.10
import PackageDescription

let package = Package(
  name: "SQLPier", platforms: [.macOS(.v13)],
  targets: [
    .executableTarget(name: "SQLPier", path: "macOS"),
    .testTarget(name: "PierTests", dependencies: ["SQLPier"], path: "tests/swift"),
  ])
