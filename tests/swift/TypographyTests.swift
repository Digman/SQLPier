import AppKit
import XCTest

@testable import SQLPier

final class TypographyTests: XCTestCase {
  private final class MemoryDefaults: UserDefaults {
    private var values = [String: Any]()
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
  }

  func testEditorLayoutPreservesLegacyDefaultsAndValidatesSettings() {
    let storage = MemoryDefaults()
    XCTAssertEqual(EditorLayout(storage: storage), EditorLayout())
    storage.set(false, forKey: "showNumbers")
    var layout = EditorLayout(storage: storage)
    XCTAssertFalse(layout.numbers)
    XCTAssertFalse(layout.highlightsLine)
    layout.highlightsLine = true
    layout.wraps = false
    layout.tabWidth = 8
    for spacing in [0, 2, 12] {
      layout.spacing = spacing
      layout.persist(in: storage)
      XCTAssertEqual(EditorLayout(storage: storage), layout)
    }
    storage.set(-1, forKey: "editor.spacing")
    storage.set(3, forKey: "editor.tabWidth")
    let fallback = EditorLayout(storage: storage)
    XCTAssertEqual(fallback.spacing, 2)
    XCTAssertEqual(fallback.tabWidth, 0)
    XCTAssertTrue(fallback.highlightsLine)
    XCTAssertFalse(fallback.wraps)
  }

  func testTabStopsFollowTheSQLFontNotTheInsertedIndent() {
    var layout = EditorLayout()
    for size: CGFloat in [11, 13, 24] {
      let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
      let space = (" " as NSString).size(withAttributes: [.font: font]).width
      for width in EditorLayout.tabWidths {
        layout.tabWidth = width
        let style = layout.paragraph(font: font)
        XCTAssertEqual(style.lineSpacing, 2)
        if width == 0 {
          XCTAssertEqual(style.tabStops, NSParagraphStyle.default.tabStops)
          layout.wraps = false
          let unwrapped = layout.paragraph(font: font)
          XCTAssertEqual(unwrapped.defaultTabInterval, style.tabStops.first?.location)
          layout.wraps = true
        } else {
          XCTAssertTrue(style.tabStops.isEmpty)
          XCTAssertEqual(style.defaultTabInterval, CGFloat(width) * space, accuracy: 0.01)
        }
      }
    }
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
