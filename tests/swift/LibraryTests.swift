import Foundation
import XCTest

@testable import SQLPier

final class LibraryTests: XCTestCase {
  func testFavoriteConflictsSearchAndDeletion() throws {
    let store = FavoriteStore(nil)
    let initial = SavedQuery(title: "Orders 2", sql: "SELECT '香港🌊' FROM orders")
    let second = SavedQuery(title: "Orders 10", sql: "SELECT 10")
    try store.change(nil, to: second)
    try store.change(nil, to: initial)
    XCTAssertEqual(store.all, [initial, second])
    XCTAssertTrue(
      initial.contains("orders 2") && initial.contains("select") && initial.contains("香港"))
    XCTAssertFalse(second.contains("香港"))
    XCTAssertThrowsError(try store.change(nil, to: initial))
    XCTAssertThrowsError(try store.change(initial, to: second))
    XCTAssertThrowsError(try store.change(nil, to: SavedQuery(title: " ", sql: "select 0")))
    XCTAssertThrowsError(try store.change(second, to: SavedQuery(title: "Orders 10", sql: "\n")))
    XCTAssertEqual(store.all, [initial, second])
    let edited = SavedQuery(title: initial.title, sql: "SELECT 3")
    try store.change(initial, to: edited)
    XCTAssertThrowsError(try store.change(initial, to: nil))
    XCTAssertEqual(store.all, [edited, second])
    let renamed = SavedQuery(title: "Sales", sql: edited.sql)
    try store.change(edited, to: renamed)
    try store.change(second, to: nil)
    XCTAssertEqual(store.all, [renamed])
    try store.change(renamed, to: nil)
    XCTAssertTrue(store.all.isEmpty)
  }

  private func withFile(_ use: (URL) throws -> Void) throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".sql")
    defer {
      if FileManager.default.fileExists(atPath: file.path) {
        try? FileManager.default.removeItem(at: file)
      }
    }
    try use(file)
  }
  func testEncodingAndExternalChange() throws {
    for (encoding, bom) in [
      (String.Encoding.utf8, Data()), (.utf8, Data([0xef, 0xbb, 0xbf])),
      (.utf16LittleEndian, Data([0xff, 0xfe])), (.utf16BigEndian, Data([0xfe, 0xff])),
    ] {
      try withFile { file in
        let original = "SELECT '店铺🌊';\r\n"
        try (bom + XCTUnwrap(original.data(using: encoding))).write(
          to: file, options: .withoutOverwriting)
        let read = try SQLDocument.open(file)
        XCTAssertEqual(read.sql, original)
        let edited = original + "SELECT 7;\r\n"
        let update = try SQLDocument.save(edited, to: file, original: read)
        let fresh = try SQLDocument.open(file)
        XCTAssertEqual(fresh.sql, edited)
        XCTAssertEqual(
          try Data(contentsOf: file), try bom + XCTUnwrap(edited.data(using: encoding)))
        let external = Data("SELECT 'elsewhere'".utf8)
        try external.write(to: file)
        XCTAssertThrowsError(try SQLDocument.save("SELECT 42", to: file, original: update))
        XCTAssertEqual(try Data(contentsOf: file), external)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try SQLDocument.save("old", to: file, original: update))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
      }
    }
  }
  func testFileLimitsAndInvalidInput() throws {
    try withFile { file in
      try Data([0xff, 0xf9, 1]).write(to: file, options: .withoutOverwriting)
      XCTAssertThrowsError(try SQLDocument.open(file))
      XCTAssertThrowsError(try SQLDocument.save("bad\u{0}file", to: file))
      try Data(repeating: 0x20, count: 8 << 20).write(to: file)
      XCTAssertThrowsError(try SQLDocument.open(file))
      XCTAssertThrowsError(try SQLDocument.save(String(repeating: "a", count: 8 << 20), to: file))
      XCTAssertThrowsError(try SQLDocument.open(file.deletingLastPathComponent()))
      let created = try SQLDocument.save("SELECT 42", to: file)
      XCTAssertEqual(try SQLDocument.open(file).sql, created.sql)
    }
  }
}
