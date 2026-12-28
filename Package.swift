// swift-tools-version: 5.10
import Foundation
import PackageDescription

// Keep local and test builds offline. Pin the same binary and checksum as Sparkle's SwiftPM manifest.
let updates = ProcessInfo.processInfo.environment["SQLPIER_UPDATES"] == "1"
let sparkle = Target.binaryTarget(
  name: "Sparkle",
  url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
  checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628")
let package = Package(
  name: "SQLPier", platforms: [.macOS(.v13)],
  targets: [
    .executableTarget(
      name: "SQLPier", dependencies: updates ? ["Sparkle"] : [], path: "macOS",
      swiftSettings: updates ? [.define("SQLPIER_UPDATES")] : [],
      linkerSettings: updates ? [
        .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
      ] : []),
    .testTarget(name: "PierTests", dependencies: ["SQLPier"], path: "tests/swift"),
  ] + (updates ? [sparkle] : []))
