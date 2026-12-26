import AppKit
import XCTest

@testable import SQLPier

final class InterfaceLayoutTests: XCTestCase {
  func testNarrowWindowReservesVisibleDatabaseControl() {
    let short = ToolbarGeometry.pickerWidth(
      sidebar: 264, window: 1250, otherItems: 560, labels: false)
    let labeled = ToolbarGeometry.pickerWidth(
      sidebar: 264, window: 1250, otherItems: 760, labels: true)
    XCTAssertEqual(short, 206)
    XCTAssertEqual(labeled, 180)
    XCTAssertEqual(ToolbarGeometry.pickerWidth(
      sidebar: 430, window: 1000, otherItems: 810, labels: true), 146)
    XCTAssertEqual(ToolbarGeometry.pickerWidth(
      sidebar: 186, window: 800, otherItems: 820, labels: true), ToolbarGeometry.pickerMinimum)
    XCTAssertEqual(ToolbarGeometry.pickerWidth(
      sidebar: 650, window: 1600, otherItems: 320, labels: false), 330)
  }

  func testPreferenceRowsCenterVariableHeightsAndReserveLabelWidths() {
    for (width, desired, minimum) in [(418, 144, 228), (604, 340, 224), (604, 40, 522)] {
      let row = NSRect(x: 0, y: 46, width: CGFloat(width), height: 36)
      for height in [CGFloat(-1), 22, 25, 27.5, 48] {
        let (caption, value) = SettingLayout.frames(
          in: row, preferred: CGFloat(desired), label: 16.5, control: height)
        XCTAssertEqual(caption.midY, row.midY)
        XCTAssertEqual(value.midY, row.midY)
        XCTAssertTrue(row.contains(caption))
        XCTAssertTrue(row.contains(value))
        XCTAssertGreaterThanOrEqual(caption.width, CGFloat(minimum))
        XCTAssertEqual(value.minX - caption.maxX, SettingLayout.gap)
        XCTAssertEqual(value.width, CGFloat(desired))
      }
    }
  }
}
