import AppKit
import XCTest

@testable import SQLPier

final class CommandSearchTests: XCTestCase {
  func testScrollInterruptsTwoTaps() {
    var gesture = ShiftGesture()
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: .shift, time: 0))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: [], time: 0.06))
    XCTAssertTrue(ShiftGesture.events.contains(.scrollWheel))
    XCTAssertFalse(gesture.update(.scrollWheel, time: 0.1))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: .shift, time: 0.14))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: [], time: 0.22))
  }

  func testIndependentTapsAndInterruptions() {
    var gesture = ShiftGesture()
    func tap(_ time: TimeInterval, _ key: UInt16 = 56, held: TimeInterval = 0.08) -> Bool {
      XCTAssertFalse(gesture.update(.flagsChanged, key: key, flags: .shift, time: time))
      return gesture.update(.flagsChanged, key: key, flags: [], time: time + held)
    }
    XCTAssertFalse(tap(0))
    XCTAssertTrue(tap(0.18, 60))
    XCTAssertFalse(tap(0.36))
    XCTAssertFalse(tap(1))
    XCTAssertFalse(tap(1.15, held: 0.41))
    XCTAssertFalse(tap(1.65))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: [.command, .shift], time: 1.8))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: .command, time: 1.85))
    XCTAssertFalse(tap(1.9))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: .shift, time: 2.1))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 60, flags: .shift, time: 2.13))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 56, flags: .shift, time: 2.16))
    XCTAssertFalse(gesture.update(.flagsChanged, key: 60, flags: [], time: 2.19))
    XCTAssertFalse(tap(2.28))
    gesture = ShiftGesture()
    XCTAssertFalse(tap(2.46))
  }

  func testExactShortcutsBeforeSuffixesAndFuzzyTitles() throws {
    let query = CommandSearch("cmd + R")
    XCTAssertLessThan(try XCTUnwrap(query.rank([], keys: ["⌘R"])),
      try XCTUnwrap(query.rank([], keys: ["⇧⌘R"])))
    XCTAssertEqual(CommandSearch("Command SHIFT r").rank([], keys: ["⇧⌘R"]), 0)
    XCTAssertEqual(CommandSearch("ctrl+Enter").rank([], keys: ["⌃↩"]), 0)
    XCTAssertEqual(CommandSearch("F9").rank([], keys: ["F9"]), 0)
    XCTAssertEqual(CommandSearch("查史").rank(["本页查询历史"]), 4)
    XCTAssertEqual(CommandSearch("  eXpLn").rank(["Explain"]), 4)
    XCTAssertNil(CommandSearch("plainx").rank(["Explain"]))
    XCTAssertNil(CommandSearch("md").rank(["Import Data", "Move Tab to New Window"]))
    XCTAssertEqual(CommandSearch("格式化 sql").rank(["格式化 SQL…"]), 1)
    XCTAssertTrue(CommandSearch(" \n").empty)
  }

  func testRenamedCommandsKeepShortcutsAndRespectExplicitChanges() throws {
    var saved: [String: Chord] = [
      "menu.organize": .function(4), "ui.columns": .function(5), "ui.definition": .function(6),
      "ui.format": Chord("k", .command),
    ]
    func decoded() throws -> [String: Chord] {
      Shortcuts.decodeBindings(try JSONEncoder().encode(saved))
    }
    let migrated = try decoded()
    XCTAssertEqual(migrated["ui.query_favorites"], .function(4))
    XCTAssertEqual(migrated["structure.open"], .function(5))
    XCTAssertEqual(migrated["structure.show"], .function(6))
    XCTAssertEqual(migrated["ui.format"], saved["ui.format"])
    saved["structure.open"] = .function(8)
    saved["structure.show"] = Shortcuts.clear
    let updated = try decoded()
    XCTAssertEqual(updated["structure.open"], .function(8))
    XCTAssertEqual(updated["structure.show"], Shortcuts.clear)
    XCTAssertTrue(Shortcuts.decodeBindings(Data()).isEmpty)
  }

  func testAliasesAndRecentCommands() {
    let keys = Shortcuts()
    for key in ["grid.copyMarkdown", "grid.markdownReport", "export.Markdown", "menu.alterTable",
      "ui.query_history", "ui.create_table", "ui.format", "command.palette"] {
      keys.register(key, CommandItem(key) {})
      keys.rememberCommand(key)
    }
    XCTAssertEqual(Array(keys.search("md", filter: 0).prefix(3)),
      ["grid.copyMarkdown", "grid.markdownReport", "export.Markdown"])
    XCTAssertEqual(keys.search("改表", filter: 0).first, "menu.alterTable")
    XCTAssertEqual(keys.search("format sql", filter: 0).first, "ui.format")
    XCTAssertEqual(keys.recentCommands.count, 6)
    XCTAssertFalse(keys.recentCommands.contains("command.palette"))
    keys.rememberCommand("ui.query_history")
    XCTAssertEqual(keys.recentCommands.first, "ui.query_history")
    XCTAssertEqual(Set(keys.recentCommands).count, 6)
  }
}
