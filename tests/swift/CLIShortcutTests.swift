import Foundation
import XCTest

@testable import SQLPier

final class CLIShortcutTests: XCTestCase {
  private let files = FileManager.default

  private func fixture(_ body: (CLIShortcut) throws -> Void) throws {
    let home = files.temporaryDirectory.appendingPathComponent("cli-\(UUID())", isDirectory: true)
    try files.createDirectory(at: home, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: home) }
    let helper = home.appendingPathComponent("应用 程序/sqlpier")
    try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: false)
    try files.createSymbolicLink(at: helper, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
    try body(CLIShortcut(home: home, helper: helper))
  }

  func testCreatesOnlyOnRequestAndKeepsTheExactTarget() throws {
    try fixture { command in
      XCTAssertEqual(command.state, .available)
      XCTAssertFalse(files.fileExists(atPath: command.home.appendingPathComponent(".local").path))
      XCTAssertEqual(command.install(), .installed)
      XCTAssertEqual(command.install(), .installed)
      XCTAssertEqual(command.state, .installed)
      XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: command.link.path), command.helper.path)
      XCTAssertEqual(command.link.path, command.home.path + "/.local/bin/sqlpier")
    }
  }

  func testPreservesExistingFileOrLinkEvenAfterInitialInspection() throws {
    try fixture { command in
      try files.createDirectory(at: command.link.deletingLastPathComponent(), withIntermediateDirectories: true)
      XCTAssertEqual(command.state, .available)
      try Data("existing".utf8).write(to: command.link, options: .withoutOverwriting)
      XCTAssertEqual(command.install(), .occupied)
      XCTAssertEqual(try Data(contentsOf: command.link), Data("existing".utf8))
      try files.removeItem(at: command.link)
      for path in ["/usr/bin/true", "missing-helper"] {
        try files.createSymbolicLink(atPath: command.link.path, withDestinationPath: path)
        XCTAssertEqual(command.state, .occupied)
        XCTAssertEqual(command.install(), .occupied)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: command.link.path), path)
        try files.removeItem(at: command.link)
      }
    }
  }

  func testUnavailableOrRedirectedPathDoesNotCreateALink() throws {
    try fixture { command in
      let local = command.home.appendingPathComponent(".local")
      let missing = CLIShortcut(home: command.home, helper: command.home.appendingPathComponent("missing"))
      XCTAssertEqual(missing.install(), .unavailable)
      XCTAssertFalse(files.fileExists(atPath: local.path))
      try files.createSymbolicLink(at: local, withDestinationURL: command.home)
      XCTAssertEqual(command.install(), .unavailable)
      XCTAssertFalse(files.fileExists(atPath: command.home.appendingPathComponent("bin").path))
      try files.removeItem(at: local)
      try Data("existing".utf8).write(to: local, options: .withoutOverwriting)
      XCTAssertEqual(command.install(), .unavailable)
      XCTAssertEqual(try Data(contentsOf: local), Data("existing".utf8))
    }
  }

  func testReadOnlyDirectoryCanRecover() throws {
    try fixture { command in
      let bin = command.link.deletingLastPathComponent()
      try files.createDirectory(at: bin, withIntermediateDirectories: true)
      try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin.path)
      defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path) }
      try XCTSkipIf(files.isWritableFile(atPath: bin.path), "Requires an unprivileged process")
      XCTAssertEqual(command.install(), .unavailable)
      XCTAssertFalse(files.fileExists(atPath: command.link.path))
      try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
      XCTAssertEqual(command.install(), .installed)
    }
  }
}
