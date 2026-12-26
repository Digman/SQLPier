import XCTest
@testable import SQLPier

final class FieldDesignTests: XCTestCase {
  private let shape = TableShape(database: "shop", table: "node", lite: false, view: false)
  private let ddl = """
    CREATE TABLE `node` (
      `id` bigint unsigned NOT NULL AUTO_INCREMENT,
      `title` varchar(40) DEFAULT NULL COMMENT 'old',
      `amount` decimal(8,2) NOT NULL DEFAULT 0.00,
      `created` datetime(6) DEFAULT CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6),
      PRIMARY KEY (`id`)
    ) ENGINE=InnoDB COMMENT='Tree''s nodes';
    """
  private var rows: Cells {
    [["id", "bigint unsigned", NSNull(), "NO", "PRI", NSNull(), "auto_increment", "", ""],
     ["title", "varchar(40)", "utf8mb4_bin", "YES", "", NSNull(), "", "", "old"],
     ["amount", "decimal(8,2)", NSNull(), "NO", "", "0.00", "", "", ""],
     ["created", "datetime(6)", NSNull(), "YES", "", "CURRENT_TIMESTAMP(6)", "", "", ""]]
  }
  private func batch() throws -> InlineColumns { try XCTUnwrap(InlineColumns(shape, rows: rows, ddl: ddl)) }

  func testSelfReferencesUseBothColumnIdentities() throws {
    var fields = [ColumnDraft(name: "id", type: "BIGINT", primary: true), ColumnDraft(name: "parent", type: "BIGINT")]
    let fk = ForeignKeyDraft(name: "fk", parent: "node", pairs: [.init(local: "parent", remote: "id")])
    var keys = TableKeys()
    keys.relations = [try .init(fk, fields: fields, shape: shape)]
    XCTAssertTrue(keys.references(fields[0].id))
    XCTAssertTrue(keys.references(fields[1].id))
    fields[0].name = "key_id"
    fields[1].name = "parent_id"
    fields.append(ColumnDraft(name: "id", type: "BIGINT", unique: true))
    fields.swapAt(0, 1)
    let updated = TableShape(database: "shop", table: "tree", lite: false, view: false)
    let sql = try TableChange.create(updated, columns: fields, options: .init(), server: nil, keys: keys).sql
    XCTAssertTrue(sql.contains("FOREIGN KEY (`parent_id`) REFERENCES `shop`.`tree` (`key_id`)"))
    fields.remove(at: 1)
    XCTAssertThrowsError(try TableChange.create(updated, columns: fields, options: .init(), server: nil, keys: keys))
    XCTAssertThrowsError(try TableKeys.Relation(fk, fields: fields, shape: shape))
  }

  func testIndexedPrimaryIsNonNullAndSupportsAutoID() throws {
    var fields = [ColumnDraft(name: "id", type: "INT", automatic: true)]
    let key = IndexDraft(shape: shape, columns: [.init(name: "id", type: "INT")], kind: .primary)
    var keys = TableKeys()
    keys.indexes = [try .init(key, fields: fields)]
    let sql = try TableChange.create(shape, columns: fields, options: .init(), server: nil, keys: keys).sql
    XCTAssertTrue(sql.contains("`id` INT NOT NULL AUTO_INCREMENT"))
    XCTAssertEqual(sql.components(separatedBy: "PRIMARY KEY").count, 2)
    fields[0].automatic = false
    let fk = ForeignKeyDraft(name: "fk", parent: "client", pairs: [.init(local: "id", remote: "id")], update: .null)
    keys.relations = [try .init(fk, fields: fields, shape: shape)]
    XCTAssertThrowsError(try TableChange.create(shape, columns: fields, options: .init(), server: nil, keys: keys))
    keys.relations = []
    fields[0].primary = true
    XCTAssertThrowsError(try TableChange.create(shape, columns: fields, options: .init(), server: nil, keys: keys))
  }

  func testDefaultSemanticsAndLiteralEscaping() throws {
    for (value, expected) in [("", ""), ("NULL", " DEFAULT NULL"), ("''", " DEFAULT ''"),
                              ("'NULL'", " DEFAULT 'NULL'"), ("O'Neil", " DEFAULT 'O''Neil'")] {
      let field = ColumnDraft(name: "title", type: "VARCHAR(40)", value: value)
      let create = try ColumnDraft.create(database: "shop", name: "t", columns: [field], lite: false)
      XCTAssertTrue(create.contains("VARCHAR(40)" + expected + "\n)"), create)
      let batch = try batch()
      batch.set(1, .comment, "test")
      batch.set(1, .defaultValue, value)
      XCTAssertTrue(try batch.sql().contains("varchar(40)" + expected + " COMMENT 'test'"))
    }
    XCTAssertEqual(try FieldDefault("0", type: "INT", lite: false).clause(required: true, lite: false), " DEFAULT 0")
    XCTAssertEqual(try FieldDefault("123", type: "TEXT", lite: false).clause(required: false, lite: false), " DEFAULT '123'")
    XCTAssertThrowsError(try FieldDefault("NULL", type: "INT", lite: false).clause(required: true, lite: false))
    XCTAssertThrowsError(try FieldDefault("'unterminated", type: "TEXT", lite: false))
    XCTAssertThrowsError(try FieldDefault("CURRENT_TIMESTAMP(3); SELECT 1", type: "DATETIME(3)", lite: false))
    XCTAssertEqual(try FieldDefault("0; SELECT 1", type: "INT", lite: false).clause(required: true, lite: false), " DEFAULT '0; SELECT 1'")
  }

  func testPrecisionAndAdvancedAttributes() throws {
    for name in ["DATETIME(3)", "TIMESTAMP(6)", "DECIMAL(14,2)", "INT(11)", "VARCHAR(120)"] {
      let spec = FieldSpec(name)
      XCTAssertTrue(ColumnDraft.validType(name))
      XCTAssertEqual(FieldSpec.compose(spec.base, length: spec.length), name)
    }
    for type in ["VARCHAR(0)", "DECIMAL(1,2)", "DATETIME(7)", "TEXT(33)", "INT(1,2)", "INT(2) NOT NULL", "TIMESTAMP(1);", "CHAR(256)"] {
      XCTAssertFalse(ColumnDraft.validType(type), type)
    }
    let batch = try batch()
    batch.set(3, .type, "DATETIME")
    XCTAssertThrowsError(try batch.sql())
    batch.set(3, .defaultValue, "CURRENT_TIMESTAMP")
    XCTAssertTrue(try batch.sql().contains("DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP;"))
    batch.set(3, .type, "DATETIME(3)")
    batch.set(3, .defaultValue, "CURRENT_TIMESTAMP(3)")
    batch.set(3, .onUpdate, "NO")
    batch.set(3, .onUpdate, "YES")
    XCTAssertTrue(try batch.sql().contains("DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)"))
    batch.set(3, .type, "DATETIME")
    batch.set(3, .defaultValue, "CURRENT_TIMESTAMP")
    batch.set(3, .onUpdate, "NO")
    XCTAssertTrue(try batch.sql().contains("DATETIME DEFAULT CURRENT_TIMESTAMP;"))
    batch.revert()
    batch.set(1, .length, "91")
    batch.set(2, .zerofill, "YES")
    XCTAssertTrue(try batch.sql().contains("VARCHAR(91) DEFAULT NULL COMMENT 'old'"))
    XCTAssertTrue(try batch.sql().contains("decimal(8,2) UNSIGNED ZEROFILL NOT NULL DEFAULT 0.00"))
    XCTAssertFalse(batch.set(1, .unsigned, "YES"))
    XCTAssertFalse(batch.set(2, .charset, "latin1"))
    batch.catalog = try MySQLCatalog(rows: [["engine", "InnoDB", "DEFAULT", NSNull()],
                                           ["encoding", "latin1", "latin1_bin", "Yes"]])
    XCTAssertTrue(batch.set(1, .charset, "latin1"))
    XCTAssertTrue(batch.set(1, .collation, "invalid"))
    XCTAssertThrowsError(try batch.sql())
    batch.set(1, .collation, "latin1_bin")
    XCTAssertTrue(try batch.sql().contains("VARCHAR(91) CHARACTER SET latin1 COLLATE latin1_bin"))
  }

  func testSelfReferenceEditorPreservesBindingWhileCorrectingSetNull() throws {
    var fields = [ColumnDraft(name: "id", type: "INT", primary: true), ColumnDraft(name: "parent", type: "INT")]
    let foreign = ForeignKeyDraft(name: "fk_tree", parent: "node", pairs: [.init(local: "parent", remote: "id")], delete: .null)
    let relation = try TableKeys.Relation(foreign, fields: fields, shape: shape)
    fields[0].name = "node_id"
    fields[1].required = true
    fields.append(ColumnDraft(name: "id", type: "INT", unique: true))
    let primary: Set<UUID> = [fields[0].id]
    XCTAssertThrowsError(try relation.resolved(fields, table: "tree", primary: primary))
    var corrected = try relation.binding(fields, table: "tree")
    XCTAssertEqual(corrected.pairs[0].remote, "node_id")
    corrected.delete = .restrict
    let tree = TableShape(database: shape.database, table: "tree", lite: false, view: false)
    let saved = try TableKeys.Relation(corrected, fields: fields, shape: tree)
    XCTAssertEqual(try saved.resolved(fields, table: "tree", primary: primary).pairs[0].remote, "node_id")
    fields.removeFirst()
    XCTAssertThrowsError(try saved.binding(fields, table: "tree"))
  }

  func testIndependentFlagAndLengthUndo() throws {
    let batch = try batch()
    batch.set(2, .zerofill, "YES")
    XCTAssertEqual(batch.value(2, .unsigned), "YES")
    batch.set(2, .zerofill, "NO")
    XCTAssertFalse(batch.hasChanges)
    batch.set(2, .zerofill, "YES")
    batch.revertCell(2, .zerofill)
    XCTAssertFalse(batch.hasChanges)
    batch.set(2, .unsigned, "YES")
    batch.set(2, .zerofill, "YES")
    batch.revertCell(2, .zerofill)
    XCTAssertTrue(try batch.sql().contains("decimal(8,2) UNSIGNED NOT NULL"))
    batch.revert()
    batch.set(1, .type, "CHAR(40)")
    batch.set(1, .length, "60")
    batch.revertCell(1, .length)
    XCTAssertEqual(batch.value(1, .type), "CHAR(40)")
    XCTAssertFalse(try batch.sql().contains("UNSIGNED"))
    batch.revert()
    batch.set(1, .length, "60")
    batch.revertCell(1, .length)
    XCTAssertFalse(batch.hasChanges)
    batch.set(0, .length, "11")
    batch.revertCell(0, .length)
    XCTAssertEqual(batch.value(0, .type), "bigint")
    XCTAssertFalse(batch.hasChanges)
  }

  func testRevertingTypeKeepsAnIndependentCompatibleLength() throws {
    let batch = try batch()
    batch.set(1, .type, "CHAR(40)")
    batch.set(1, .length, "60")
    batch.revertCell(1, .type)
    XCTAssertEqual(batch.value(1, .type), "VARCHAR(60)")
    XCTAssertTrue(batch.changed(1, .length))
    XCTAssertTrue(try batch.sql().contains("VARCHAR(60) DEFAULT NULL COMMENT 'old'"))
    batch.revertCell(1, .length)
    XCTAssertFalse(batch.hasChanges)
    batch.set(1, .type, "DECIMAL(8,2)")
    batch.revertCell(1, .type)
    XCTAssertFalse(batch.hasChanges)
  }

  func testRevertingACombinedTypeDoesNotLeaveAShorterLength() throws {
    let batch = try batch()
    batch.set(1, .type, "CHAR(1)")
    batch.revertCell(1, .type)
    XCTAssertEqual(batch.value(1, .type), "varchar(40)")
    XCTAssertFalse(batch.hasChanges)
    XCTAssertThrowsError(try batch.sql())
    batch.set(1, .length, "60")
    batch.set(1, .type, "CHAR(1)")
    batch.revertCell(1, .type)
    XCTAssertFalse(batch.hasChanges)
    batch.set(1, .length, "60")
    batch.revert(1)
    batch.set(1, .type, "CHAR(60)")
    batch.revertCell(1, .type)
    XCTAssertFalse(batch.hasChanges)
  }

  func testNumericFlagEditsMatchCopiedTypeAndPreview() throws {
    let batch = try batch()
    let original = rows[2][1]
    batch.set(2, .zerofill, "YES")
    XCTAssertEqual(batch.display(2, .type), "decimal(8,2) UNSIGNED ZEROFILL")
    XCTAssertEqual(batch.copyValue(2, index: 1, original: original) as? String, batch.display(2, .type))
    XCTAssertTrue(try batch.sql().contains(batch.display(2, .type) + " NOT NULL"))
    batch.set(2, .zerofill, "NO")
    XCTAssertEqual(batch.copyValue(2, index: 1, original: original) as? String, "decimal(8,2)")
    batch.set(0, .unsigned, "NO")
    XCTAssertEqual(batch.display(0, .type), "bigint")
    XCTAssertEqual(batch.copyValue(0, index: 1, original: rows[0][1]) as? String, "bigint")
    XCTAssertTrue(try batch.sql().contains("`id` bigint NOT NULL AUTO_INCREMENT"))
  }

  func testStagedMovesAndCommentShareOneAlter() throws {
    let batch = try batch()
    try batch.move(from: 1, to: 3)
    XCTAssertEqual(batch.order, [0, 2, 3, 1])
    batch.set(1, .name, "label")
    batch.set(1, .comment, "user's name")
    batch.set(3, .name, "created_at")
    let statement = try batch.sql(tableComment: "new 'table'")
    let change = try TableChange.alter(shape, sql: statement)
    XCTAssertEqual(change.statements, 1)
    XCTAssertTrue(statement.contains("CHANGE COLUMN `title` `label` varchar(40) DEFAULT NULL COMMENT 'user''s name' AFTER `created_at`"))
    XCTAssertTrue(statement.hasSuffix("COMMENT='new ''table''';"))
    XCTAssertEqual(batch.copyValue(3, index: 0, original: "title") as? String, "label")
    try batch.move(from: 3, to: 1)
    XCTAssertFalse(try batch.sql().contains(" AFTER "))
    batch.revert()
    XCTAssertFalse(batch.hasChanges)
    XCTAssertEqual(try batch.sql(tableComment: ""), "ALTER TABLE `shop`.`node`\n  COMMENT='';")
    XCTAssertThrowsError(try batch.sql(tableComment: String(repeating: "a", count: 2049)))
    try batch.move(from: 2, to: 0)
    XCTAssertTrue(try batch.sql().contains("MODIFY COLUMN `amount` decimal(8,2) NOT NULL DEFAULT 0.00 FIRST"))
    batch.revert(2)
    XCTAssertFalse(batch.hasChanges)
  }

  func testTableCommentIsNotAColumnOrPartitionComment() {
    XCTAssertEqual(TableComment.read(ddl), "Tree's nodes")
    XCTAssertEqual(TableComment.read("CREATE TABLE `t` (`c` varchar(10) COMMENT 'x)y') ENGINE=InnoDB"), "")
    XCTAssertEqual(TableComment.read("CREATE TABLE `t` (`c` int) PARTITION BY HASH (`c`) (PARTITION p0 COMMENT='p')"), "")
    XCTAssertNil(TableComment.read("CREATE TABLE `t` (`c` int) COMMENT='a\\b'"))
    XCTAssertNil(TableComment.read("invalid"))
  }
}
