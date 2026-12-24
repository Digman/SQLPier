import AppKit
import XCTest

@testable import SQLPier

final class TypographyTests: XCTestCase {
  private final class MemoryDefaults: UserDefaults {
    private var values = [String: Any]()
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
  }

  func testStoredFamiliesSizesAndFallback() {
    let storage = MemoryDefaults()
    storage.set(17, forKey: "sqlSize")
    XCTAssertEqual(TextStyle(.sql, storage: storage).size, 17)
    for role in TextRole.allCases {
      let n = role.sizes.upperBound
      let style = TextStyle(role, family: "Menlo", size: n)
      style.persist(role, in: storage)
      let saved = TextStyle(role, storage: storage)
      XCTAssertEqual(saved.family, "Menlo")
      XCTAssertEqual(saved.font.familyName, "Menlo")
      XCTAssertEqual(saved.size, n)
      XCTAssertTrue(saved.lineHeight >= CGFloat(n))
      let fallback = TextStyle(role, family: "SQLPier test unavailable 009872", size: 1000)
      XCTAssertEqual(fallback.family, "")
      XCTAssertEqual(fallback.size, role.defaultSize)
    }
    XCTAssertEqual(storage.integer(forKey: "sqlSize"), 24)
    XCTAssertEqual(storage.integer(forKey: "browserSize"), 20)
  }
}
