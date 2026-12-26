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

  func testXMLRoundTripKeepsFieldBytesAndColumnPositions() throws {
    let mark = "\u{feff}"
    let names = [mark + "id", "v", "v", "v"]
    let text = "A&" + mark + "港\r\n<end>"
    let xml = try SQL.export("XML", names, [[mark + "a", text, "", NSNull()]], table: "t", lite: true)
    let result = try read(mark + xml, .xml)
    XCTAssertEqual(result.names, names)
    XCTAssertEqual(result.rows, [[mark + "a", text, "", nil]])
  }

  func testXMLAttributeTextAndCDATAKeepTheirContent() throws {
    let mark = "\u{feff}"
    let input = """
      <data><row id="\(mark)a" xmlns:xsi="urn:test">
        <field name="\(mark)v">b&#xFEFF;&#65279;<![CDATA[\(mark)&#65279;]]></field>
        <empty/><missing xsi:nil="true"/>
      </row></data>
      """
    let result = try read(input, .xml)
    XCTAssertEqual(result.names, ["id", mark + "v", "empty", "missing"])
    XCTAssertEqual(result.rows, [[mark + "a", "b" + String(repeating: mark, count: 3) + "&#65279;", "", nil]])

    let attrs = try read("<row \u{e9}='one' e\u{301}='two'/>", .xml)
    let values = Dictionary(uniqueKeysWithValues: zip(attrs.names.map { Data($0.utf8) }, attrs.rows[0]))
    XCTAssertEqual(values, [Data("\u{e9}".utf8): "one", Data("e\u{301}".utf8): "two"])
  }

  func testXMLRowTagMatchesOnlyTheRequestedSpelling() throws {
    let a = "Caf\u{e9}", b = "Cafe\u{301}"
    let data = Data("<data><\(a) id='1'/><\(b) id='2'/></data>".utf8)
    XCTAssertEqual(try StructuredRows.read(data, format: .xml, rowTag: a).rows, [["1"]])
    XCTAssertEqual(try StructuredRows.read(data, format: .xml, rowTag: "<\(b)>").rows, [["2"]])
  }

  func testXMLRejectsDeclarationsAndPartialOrAmbiguousRows() {
    let row = "<row><v>1</v></row>"
    for input in [
      "<!DOCTYPE row>" + row, "<!ENTITY note 'test'>" + row,
      "<?xml version='1.0' encoding='ISO-8859-1'?>" + row,
      "<data>" + row + "<row><v>2", "<row><v><x/></v></row>",
      "<row id='a'><id>b</id></row>", "<row><v null='true'>data</v></row>",
      String(repeating: "<a>", count: 64) + row + String(repeating: "</a>", count: 64),
    ] {
      XCTAssertThrowsError(try read(input, .xml), input)
    }
  }

  func testPositionAndNulls() throws {
    let table = try read(#"{"columns":["a","a"],"rows":[[null,""],["NULL","汉"]]}"#)
    XCTAssertEqual(table.names, ["a", "a"])
    XCTAssertEqual(table.rows, [[nil, ""], ["NULL", "汉"]])
    XCTAssertThrowsError(try read(#"{"columns":["a","b"],"rows":[[null,""],["short"]]}"#)) {
      XCTAssertEqual($0 as? RecordWidthError, RecordWidthError(record: 2, found: 1, expected: 2))
    }
    let xml = try read("<data><row><v>123</v></row></data>", .xml)
    XCTAssertEqual(xml.rows, [["123"]])
  }
}
