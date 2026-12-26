import XCTest

@testable import SQLPier

final class StructureActionTests: XCTestCase {
  let shape = TableShape(database: "d`b", table: "items", lite: false, view: false)
  let names = ["id", "full`name", "price", "updated"]
  let listing = """
    CREATE TABLE `items` (
      `id` bigint NOT NULL AUTO_INCREMENT,
      `full``name` varchar(80) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT 'k,v' COMMENT 'x,y',
      `price` decimal(12,2) NOT NULL DEFAULT 0.00,
      `updated` datetime DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
      PRIMARY KEY (`id`),
      UNIQUE KEY `ix``search` (`full``name`(12),`price` DESC)
    ) ENGINE=InnoDB;
    """
  let fields = [
    IndexColumn(name: "full`name", type: "varchar(80)"),
    IndexColumn(name: "price", type: "decimal(12,2)"),
    IndexColumn(name: "updated", type: "datetime"),
  ]
  let headers = [
    "Key_name", "Non_unique", "Seq_in_index", "Column_name", "Collation",
    "Sub_part", "Index_type", "Index_comment", "Visible", "Expression",
  ]
  var rows: Cells {
    [
      ["ix`search", "0", "2", "price", "D", NSNull(), "BTREE", "", "YES", NSNull()],
      ["ix`search", "0", "1", "full`name", "A", "12", "BTREE", "", "YES", NSNull()],
    ]
  }

  private func moveColumn(_ source: Int, to destination: Int, names: [String], ddl: String,
                          in target: TableShape? = nil) throws -> String {
    let table = target ?? shape
    let metadata: Cells = names.map { [$0] + Array(repeating: "", count: table.lite ? 5 : 8) }
    guard let columns = InlineColumns(table, rows: metadata, ddl: ddl) else {
      throw PierError(L("structure.noDefinition"))
    }
    try columns.move(from: source, to: destination)
    return try columns.sql()
  }

  func testMoveUsesCompleteDefinitionAndFinalNeighbor() throws {
    let move = try moveColumn(1, to: 3, names: names, ddl: listing)
    XCTAssertEqual(
      move,
      """
      ALTER TABLE `d``b`.`items`
        MODIFY COLUMN `full``name` varchar(80) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT 'k,v' COMMENT 'x,y' AFTER `updated`;
      """)
    let first = try moveColumn(3, to: 0, names: names, ddl: listing)
    XCTAssertTrue(first.hasSuffix("ON UPDATE CURRENT_TIMESTAMP FIRST;"))
    XCTAssertTrue(
      try moveColumn(3, to: 2, names: names, ddl: listing).hasSuffix(" AFTER `full``name`;"))
    XCTAssertTrue(
      try moveColumn(0, to: 1, names: names, ddl: listing).hasSuffix(" AFTER `full``name`;"))
    XCTAssertEqual(SQLScript(move, lite: false).statements.count, 1)
  }

  func testRecheckIgnoresOnlyTheServerSequence() {
    let busy = listing.replacingOccurrences(
      of: "ENGINE=InnoDB", with: "ENGINE=InnoDB AUTO_INCREMENT=99")
    XCTAssertTrue(TableShape.sameDDL(listing, busy))
    XCTAssertTrue(TableShape.sameDDL(busy, busy.replacingOccurrences(of: "=99", with: "=1000")))
    for change in [
      listing.replacingOccurrences(of: "bigint", with: "int"),
      listing.replacingOccurrences(of: "utf8mb4_bin", with: "utf8mb4_general_ci"),
      listing.replacingOccurrences(of: "x,y", with: "x,y AUTO_INCREMENT=99"),
      listing.replacingOccurrences(of: "DESC", with: "ASC"),
    ] {
      XCTAssertFalse(TableShape.sameDDL(busy, change))
    }
    XCTAssertFalse(TableShape.sameDDL("", ""))
  }

  func testDifferentUTF8SpellingsAndLeadingSpaceArePreserved() throws {
    let first = "é"
    let second = "e\u{301}"
    let sql = "CREATE TABLE `items` (\n `\(first)` int,\n `\(second)` bigint\n) ENGINE=InnoDB;"
    let rows: Cells = [[first, "int"], [second, "bigint"]]
    XCTAssertEqual(TableShape.metadataRow(in: rows, key: 0, preferred: first), 0)
    XCTAssertEqual(TableShape.metadataRow(in: rows, key: 0, preferred: second), 1)
    XCTAssertNil(TableShape.metadataRow(in: rows, key: 0, preferred: "gone"))
    XCTAssertNil(TableShape.metadataRow(in: rows, key: -1, preferred: second))
    XCTAssertEqual(TableShape.metadataRow(in: rows, key: 0, preferred: nil), 0)
    XCTAssertEqual(shape.columnDefinition(first, ddl: sql), "int")
    XCTAssertEqual(shape.columnDefinition(second, ddl: sql), "bigint")
    let moved = try moveColumn(1, to: 0, names: [first, second], ddl: sql)
    XCTAssertTrue(moved.hasSuffix(" bigint FIRST;"))
    var data = self.rows
    for i in data.indices { data[i][0] = " ix`search" }
    let ddl = listing.replacingOccurrences(of: "`ix``search`", with: "` ix``search`")
    let original = try ExistingIndex(
      name: " ix`search", fields: fields, headers: headers, rows: data, ddl: ddl)
    var draft = IndexDraft(
      shape: shape, columns: original.columns, name: original.name,
      kind: original.kind, existing: [original.name], original: original)
    XCTAssertThrowsError(try draft.sql())
    draft.columns[0].prefix = "8"
    XCTAssertTrue(try draft.sql().contains("ADD UNIQUE INDEX ` ix``search`"))
  }

  func testRefuseStaleOrUnsafeMoves() {
    for pair in [(-1, 0), (0, 8), (0, 0)] {
      XCTAssertThrowsError(try moveColumn(pair.0, to: pair.1, names: names, ddl: listing))
    }
    for list in [
      names.reversed().map { $0 }, Array(names.dropLast()), ["id", "id", "price", "updated"],
    ] {
      XCTAssertThrowsError(try moveColumn(1, to: 0, names: list, ddl: listing))
    }
    for invalid in [
      "int; DROP TABLE x", "int, ADD a int", "int /* extra */", "varchar(10) DEFAULT 'x",
    ] {
      let ddl = listing.replacingOccurrences(of: "bigint NOT NULL AUTO_INCREMENT", with: invalid)
      XCTAssertThrowsError(try moveColumn(0, to: 2, names: names, ddl: ddl))
    }
    for s in [
      TableShape(database: "d", table: "items", lite: false, view: true),
      TableShape(database: "main", table: "items", lite: true, view: false),
    ] {
      XCTAssertThrowsError(try moveColumn(1, to: 0, names: names, ddl: listing, in: s))
    }
  }

  func testEditIndexPreservesPrefixOrderAndConstraintUntilChanged() throws {
    let name = "ix`search"
    XCTAssertEqual(
      shape.indexDefinition(name, ddl: listing),
      "UNIQUE KEY `ix``search` (`full``name`(12),`price` DESC)")
    XCTAssertEqual(shape.indexDefinition("PRIMARY", ddl: listing), "PRIMARY KEY (`id`)")
    let item = try ExistingIndex(
      name: name, fields: fields, headers: headers, rows: rows, ddl: listing)
    XCTAssertEqual(item.kind, .unique)
    XCTAssertEqual(item.columns.map(\.name), ["full`name", "price"])
    XCTAssertEqual(item.columns.map(\.prefix), ["12", ""])
    XCTAssertEqual(item.columns.map(\.order), ["", "DESC"])
    var draft = IndexDraft(
      shape: shape, columns: item.columns, name: name, kind: item.kind,
      existing: [name, "taken"], hasPrimary: true, original: item)
    XCTAssertThrowsError(try draft.sql())
    draft.columns[0].prefix = "8"
    XCTAssertEqual(
      try draft.sql(),
      """
      ALTER TABLE `d``b`.`items`
        DROP INDEX `ix``search`,
        ADD UNIQUE INDEX `ix``search` (`full``name`(8), `price` DESC);
      """)
    draft.name = "taken"
    XCTAssertThrowsError(try draft.sql())
    draft.name = "x`yz"
    draft.kind = .regular
    XCTAssertTrue(try draft.sql().contains("ADD INDEX `x``yz`"))
    draft.kind = .primary
    XCTAssertThrowsError(try draft.sql())
    draft.kind = .fullText
    XCTAssertThrowsError(try draft.sql())
  }

  func testUnexpectedIndexDetailsNeverProduceLossyRecreation() {
    func parse(_ values: Cells, _ ddl: String) throws -> ExistingIndex {
      try ExistingIndex(name: "ix`search", fields: fields, headers: headers, rows: values, ddl: ddl)
    }
    for (i, change) in [
      (1, "1"), (2, "1"), (3, "missing"), (4, "X"), (6, "HASH"),
      (7, "preserve me"), (8, "NO"), (9, "lower(note)"),
    ] {
      var copy = rows
      copy[0][i] = change
      XCTAssertThrowsError(try parse(copy, listing))
    }
    for detail in [") USING HASH", ") COMMENT 'keep'", ") INVISIBLE", ") ALGORITHM=INPLACE"] {
      XCTAssertThrowsError(
        try parse(rows, listing.replacingOccurrences(of: "DESC)", with: "DESC" + detail)))
    }
    XCTAssertThrowsError(try parse([], listing))
    XCTAssertThrowsError(try parse([rows[1]], listing))
    XCTAssertThrowsError(try parse(rows, listing.replacingOccurrences(of: "(12)", with: "(15)")))
  }
}
