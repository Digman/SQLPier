import AppKit
import XCTest

@testable import SQLPier

final class WorkPageTests: XCTestCase {
  func testFunctionKeysKeepTheirIdentityAndIndependentModifiers() throws {
    let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    for (index, code) in codes.enumerated() {
      let number = index + 1
      let key = Chord.function(number).key
      for modifiers: NSEvent.ModifierFlags in [[], .option, .command, .control, [.command, .shift]] {
        let event = try XCTUnwrap(NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers.union(.function),
          timestamp: 0, windowNumber: 0, context: nil, characters: key,
          charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        XCTAssertEqual(Chord(event), Chord.function(number, modifiers))
      }
    }
  }

  func testMoveDoesNotCrossThePinnedBoundary() {
    XCTAssertNil(PageOrder.destination(1, pinned: false, pinnedCount: 0, count: 0))
    XCTAssertNil(PageOrder.destination(3, pinned: true, pinnedCount: 0, count: 3))
    XCTAssertNil(PageOrder.destination(1, pinned: false, pinnedCount: 3, count: 3))
    XCTAssertNil(PageOrder.destination(1, pinned: false, pinnedCount: 10, count: 3))
    XCTAssertEqual(PageOrder.destination(99, pinned: true, pinnedCount: 2, count: 6), 1)
    XCTAssertEqual(PageOrder.destination(-1, pinned: false, pinnedCount: 2, count: 6), 2)
    XCTAssertEqual(PageOrder.destination(4, pinned: false, pinnedCount: 2, count: 6), 4)
    XCTAssertEqual(PageOrder.destination(88, pinned: false, pinnedCount: 2, count: 6), 5)
  }

  func testSessionFilesCannotMixSqlWithTableRecipes() throws {
    let decoder = JSONDecoder()
    func page(_ values: [String: Any]) throws -> MainWindow.SavedTab {
      var json: [String: Any] = ["caption": "Orders", "database": "main", "sql": ""]
      for (key, value) in values { json[key] = value }
      return try decoder.decode(MainWindow.SavedTab.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let draft = try page(["sql": "SELECT '🪴';", "cursor": -6, "selection": 99])
    XCTAssertTrue(draft.valid)
    XCTAssertNil(draft.table)
    XCTAssertEqual(draft.range, NSRange(location: 0, length: draft.sql.utf16.count))
    XCTAssertEqual(try page(["sql": "ab", "cursor": 99, "selection": 8]).range,
                   NSRange(location: 2, length: 0))
    XCTAssertFalse(try page(["table": "orders", "sql": "DELETE FROM orders;"]).valid)
    XCTAssertFalse(try page(["table": "o\0rders"]).valid)
    XCTAssertFalse(try page(["table": ""]).valid)
    let table = try page(["table": "orders", "pinned": true])
    XCTAssertTrue(table.valid)
    XCTAssertEqual(table.pinned, true)
  }
}
