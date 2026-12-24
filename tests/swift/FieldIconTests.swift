import AppKit
import XCTest

@testable import SQLPier

final class FieldIconTests: XCTestCase {
  func testTypeFamilies() {
    let groups: [FieldIcon: [String]] = [
      .text: [
        "varchar(80)", "TINYTEXT", "MEDIUMTEXT", "LONGTEXT", "CLOB", "char(1) binary",
        "NATIONAL CHARACTER VARYING(3)", "text", "nvarchar(40)",
      ],
      .integer: ["int(11)", "UNSIGNED BIG INT", "int8", "bigint unsigned", "tinyint(1)", "SERIAL"],
      .decimal: ["DECIMAL(10,2)", "NUMERIC", "double precision", "real", "float"],
      .boolean: ["boolean", "bool"], .bits: ["bit(64)"],
      .date: ["DATE", "Year(4)"], .dateTime: ["datetime(3)", "timestamp(6)"], .time: ["TIME"],
      .choice: ["enum('date','INT','point')"], .set: ["SET('text', 'json')"],
      .binary: ["BINARY(16)", "long varbinary", "varbinary(20)", "tinyblob", "BLOB", "longblob"],
      .json: ["json", "JSONB"],
      .spatial: ["point", "multilinestring", "polygon", "geometrycollection"],
      .uuid: ["UUID"], .network: ["inet4", "INET6"], .vector: ["Vector(1024)"],
      .other: ["", "custom_domain", "color_map(10)"],
    ]
    for (icon, names) in groups {
      for name in names {
        XCTAssertEqual(FieldIcon.type(name), icon, name)
        XCTAssertEqual(FieldIcon.type(name, primary: true), .primary)
      }
    }
    XCTAssertEqual(FieldIcon.allCases.count, groups.count + 1)
    for type in ColumnDraft.types { XCTAssertNotEqual(FieldIcon.type(type), .other, type) }
  }
}

extension FieldIconTests {
  func testOutlineMetricsAndBackingScales() throws {
    for compact in [false, true] {
      let width: CGFloat = compact ? 8 : 10
      for family in FieldIcon.allCases {
        let path = family.outline(compact: compact)
        let label = String(describing: family) + (compact ? " (tree)" : " (inspector)")
        XCTAssertEqual(path.lineWidth, compact ? 1 : 1.15, accuracy: 0.001, label)
        XCTAssertEqual(path.lineJoinStyle, .round, label)
        XCTAssertEqual(path.lineCapStyle, .round, label)
        XCTAssertEqual(path.bounds.midX, 7, accuracy: 0.35, label)
        XCTAssertEqual(path.bounds.midY, 7, accuracy: 0.35, label)
        for scale in [1, 2] {
          let side = 14 * scale
          let bytes = try XCTUnwrap(
            NSBitmapImageRep(
              bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
              colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32))
          let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bytes))
          NSGraphicsContext.saveGraphicsState()
          NSGraphicsContext.current = context
          context.cgContext.clear(.init(x: 0, y: 0, width: side, height: side))
          context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
          NSColor.black.setStroke()
          path.stroke()
          NSGraphicsContext.restoreGraphicsState()
          var bounds = CGRect.null
          for y in 0..<side {
            for x in 0..<side where (bytes.colorAt(x: x, y: y)?.alphaComponent ?? 0) >= 0.33 {
              bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
          }
          let factor = CGFloat(scale)
          XCTAssertFalse(bounds.isNull, label)
          XCTAssertEqual(bounds.midX / factor, 7, accuracy: 0.5, label)
          XCTAssertEqual(bounds.midY / factor, 7, accuracy: 0.5, label)
          XCTAssertEqual(bounds.width / factor, width, accuracy: 1.1, label)
          XCTAssertEqual(bounds.height / factor, width, accuracy: 1.1, label)
          XCTAssertTrue(
            CGRect(x: 1, y: 1, width: side - 2, height: side - 2).contains(bounds), label)
        }
      }
    }
  }
}
