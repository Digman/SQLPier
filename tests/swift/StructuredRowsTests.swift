import Foundation
import XCTest

@testable import SQLPier

final class StructuredRowsTests: XCTestCase {
  private func read(_ s: String, _ f: ImportFormat = .json) throws -> StructuredRows {
    try StructuredRows.read(Data(s.utf8), format: f, rowTag: "row")
  }

  func testRecordShapeAndOriginalTokens() throws {
    let t = try read(#"[{"汉":9007199254740991234.00,"a":null},{"a":"a,\"b","b":true}]"#)
    XCTAssertEqual(t.names, ["汉", "a", "b"])
    XCTAssertEqual(t.rows, [["9007199254740991234.00", nil, nil], [nil, "a,\"b", "true"]])
    for s in [#"[]"#, #"[{"x":1,"\u0078":2}]"#, #"[{"key":[]}]"#, #"[{"bad":1},]"#] {
      XCTAssertThrowsError(try read(s))
    }
  }

  func testPositionAndNulls() throws {
    let table = try read(#"{"columns":["a","a"],"rows":[[null,""],["NULL","汉"]]}"#)
    XCTAssertEqual(table.names, ["a", "a"])
    XCTAssertEqual(table.rows, [[nil, ""], ["NULL", "汉"]])
    let xml = try read("<data><row><v>123</v></row></data>", .xml)
    XCTAssertEqual(xml.rows, [["123"]])
  }
}
