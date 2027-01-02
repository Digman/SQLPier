import Foundation

/// A direct table command is fully qualified and built by a designer. Editor
/// SQL, database drafts and stored object definitions never enter this path.
struct TableChange {
  enum Action: Equatable {
    case create, copy, rename, alter, empty, drop, remove
  }
  /// The designer knows which metadata it changed. Never infer this from editor SQL.
  enum Alteration { case columns, keys, comment }
  let alteration: Alteration?
  let shape: TableShape
  let action: Action
  let sql: String
  let statements: Int
  let ddlEscapes: Bool
  let destination: String
  let destinationDatabase: String
  let removes: String?
  let sqliteIndex: String?

  var destinationShape: TableShape {
    TableShape(database: destinationDatabase, table: destination, lite: shape.lite, view: false)
  }

  /// 复制只修改目标。改名同时使旧名和新名下的读取失效。
  var affectedShapes: [TableShape] {
    switch action {
    case .copy: return [destinationShape]
    case .rename: return [shape, destinationShape]
    default: return [shape]
    }
  }

  var confirmation: String? {
    switch action {
    case .drop, .remove: return L("menu.drop")
    case .empty: return L("output.clear")
    default: return nil
    }
  }

  private init(
    _ shape: TableShape, _ action: Action, sql: String, statements: Int = 1, parsed: SQLScript? = nil,
    generatedLiterals: Bool = false, alteration: Alteration? = nil,
    destination: String? = nil, destinationDatabase: String? = nil, removes: String? = nil, sqliteIndex: String? = nil
  ) throws {
    guard !shape.view, !shape.database.isEmpty, !shape.table.isEmpty, !sql.utf8.contains(0),
      !shape.lite || SQL.sameName(shape.database, "main"), (1...128).contains(statements)
    else { throw PierError(L("structure.invalid")) }
    let script = parsed ?? SQLScript(sql, lite: shape.lite)
    var escapes = false
    guard script.statements.count == statements,
      !script.spans.contains(where: { span in
        switch span.kind {
        case .invalid, .directive, .delimiter: return true
        case .line, .comment: return !shape.lite
        case .quoted:
          guard !shape.lite else { return false }
          let text = script.text.substring(with: span.range)
          guard text.utf8.first != 96, text.utf8.contains(92) else { return false }
          // 只有设计器生成的字符串有确定的转义语义，原始列定义不作猜测。
          guard generatedLiterals, text.utf8.first == 39,
            !text.replacingOccurrences(of: "\\\\", with: "", options: .literal).utf8.contains(92)
          else { return true }
          escapes = true
          return false
        }
      })
    else { throw PierError(L("structure.invalid")) }
    self.shape = shape
    self.action = action
    self.alteration = alteration
    self.sql = sql
    self.statements = statements
    ddlEscapes = escapes
    self.destination = destination ?? shape.table
    self.destinationDatabase = destinationDatabase ?? shape.database
    self.removes = removes
    self.sqliteIndex = sqliteIndex
  }

  static func create(_ shape: TableShape, sql: String, generatedLiterals: Bool = false) throws -> Self {
    guard sql.hasPrefix("CREATE TABLE " + shape.target + " (") else {
      throw PierError(L("structure.invalid"))
    }
    return try Self(shape, .create, sql: sql, generatedLiterals: generatedLiterals)
  }

  static func create(
    _ shape: TableShape, columns: [ColumnDraft], options: TableOptions, server: MySQLCatalog?,
    keys: TableKeys
  ) throws -> Self {
    let create = try ColumnDraft.create(database: shape.database, name: shape.table,
      columns: columns, lite: shape.lite, options: options, server: server, keys: keys)
    guard shape.lite, !keys.indexes.isEmpty else { return try Self.create(shape, sql: create, generatedLiterals: true) }
    // SQLite indexes are separate statements. Use the same private transaction
    // as a table copy so a failing index cannot leave half a new table.
    let indexes = try keys.resolvedIndexes(shape, columns: columns).map { try $0.sql() }
    let script = (["BEGIN IMMEDIATE;", create] + indexes + ["COMMIT;"]).joined(separator: "\n")
    return try Self(shape, .create, sql: script, statements: 3 + indexes.count)
  }

  static func copy(_ source: TableShape, to name: String, data: Bool, fields: Cells, in database: String? = nil) throws -> Self
  {
    var sql = try source.copyStatement(to: name, data: data, fields: fields, in: database)
    if data {
      // SQLite can roll back both statements on a private connection. MySQL
      // auto-commits CREATE, so INSERT failure must not replay CREATE.
      sql = source.lite ? "BEGIN IMMEDIATE;\n" + sql + "\nCOMMIT;" : sql + "\nCOMMIT;"
    }
    return try Self(
      source, .copy, sql: sql, statements: data ? (source.lite ? 4 : 3) : 1,
      destination: name, destinationDatabase: database)
  }

  static func rename(_ shape: TableShape, to name: String) throws -> Self {
    guard StoredObject.valid(name), !SQL.sameName(shape.table, name),
      shape.lite || name.unicodeScalars.count <= 64
    else { throw PierError(L("object.invalidName")) }
    let sql =
      shape.lite
      ? "ALTER TABLE \(shape.target) RENAME TO \(SQL.ident(name));"
      : "RENAME TABLE \(shape.target) TO \(SQL.qualified(shape.database, name));"
    return try Self(shape, .rename, sql: sql, destination: name)
  }

  static func removeTable(_ shape: TableShape, empty: Bool) throws -> Self {
    let verb = empty ? (shape.lite ? "DELETE FROM " : "TRUNCATE TABLE ") : "DROP TABLE "
    return try Self(
      shape, empty ? .empty : .drop, sql: verb + shape.target + ";",
      removes: shape.target)
  }

  enum Part { case column, index, foreignKey }

  static func remove(_ shape: TableShape, _ part: Part, name: String) throws -> Self {
    guard !name.isEmpty else { throw PierError(L("structure.invalid")) }
    let sql: String
    switch part {
    case .column: sql = "ALTER TABLE \(shape.target) DROP COLUMN \(SQL.ident(name));"
    case .index:
      guard shape.lite ? !name.hasPrefix("sqlite_autoindex_") : name.uppercased() != "PRIMARY"
      else { throw PierError(L("structure.constraint")) }
      sql = shape.dropIndex(name)
    case .foreignKey:
      guard !shape.lite else { throw PierError(L("structure.invalid")) }
      sql = "ALTER TABLE \(shape.target) DROP FOREIGN KEY \(SQL.ident(name));"
    }
    return try Self(
      shape, .remove, sql: sql, alteration: part == .column ? .columns : .keys,
      removes: shape.target + " · " + SQL.ident(name),
      sqliteIndex: shape.lite && part == .index ? name : nil)
  }

  static func alter(_ shape: TableShape, sql: String, generatedLiterals: Bool = false,
    alteration: Alteration = .columns) throws -> Self {
    let prefix = "ALTER TABLE " + shape.target
    let script = SQLScript(sql, lite: shape.lite)
    let statements = script.statements
    func text(_ range: NSRange) -> String {
      script.text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func matchesTable(_ range: NSRange) -> Bool {
      let statement = text(range)
      guard statement.utf8.starts(with: prefix.utf8), statement.hasSuffix(";"),
        statement.dropFirst(prefix.count).first?.isWhitespace == true else { return false }
      let start = script.text.range(of: prefix, options: .literal, range: range)
      guard start.location != NSNotFound else { return false }
      let suffix = NSRange(location: NSMaxRange(start), length: statement.utf16.count - prefix.utf16.count - 1)
      return validAlter(suffix, in: script, lite: shape.lite)
    }
    if shape.lite, statements.count >= 4,
      text(statements[0]) == "BEGIN IMMEDIATE;", text(statements[statements.count - 1]) == "COMMIT;",
      statements.dropFirst().dropLast().allSatisfy(matchesTable)
    {
      return try Self(shape, .alter, sql: sql, statements: statements.count, parsed: script, alteration: alteration)
    }
    guard sql.hasSuffix(";") else { throw PierError(L("structure.invalid")) }
    if !matchesTable(NSRange(location: 0, length: script.text.length)) {
      let indexTarget = " ON " + (shape.lite ? SQL.ident(shape.table) : shape.target) + " ("
      let start = ["CREATE INDEX ", "CREATE UNIQUE INDEX ", "CREATE FULLTEXT INDEX "].map {
        $0 + (shape.lite ? SQL.ident(shape.database) + "." : "")
      }
      guard
        let name = script.spans.first(where: { span in
          span.kind == .quoted && start.contains(script.text.substring(to: span.range.location))
        }), script.text.substring(with: name.range).hasPrefix("`"),
        script.text.substring(from: NSMaxRange(name.range)).utf8.starts(with: indexTarget.utf8)
      else { throw PierError(L("structure.invalid")) }
    }
    return try Self(shape, .alter, sql: sql, parsed: script, generatedLiterals: generatedLiterals, alteration: alteration)
  }

  // A destructive action has its own confirmation route. The index editor
  // can replace an index only in a single DROP + ADD statement.
  private static func validAlter(_ suffix: NSRange, in script: SQLScript, lite: Bool) -> Bool {
    let masked = NSMutableString(string: script.text.substring(with: suffix))
    for span in script.spans.reversed() where span.kind == .quoted && NSLocationInRange(span.range.location, suffix) {
      guard NSMaxRange(span.range) <= NSMaxRange(suffix) else { return false }
      masked.replaceCharacters(in: NSRange(location: span.range.location - suffix.location, length: span.range.length), with: "?")
    }
    let clauses = (masked as String).components(separatedBy: ",\n").map {
      $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    guard clauses.allSatisfy({ MySQLColumn.singleDefinition($0, lite: lite) }) else { return false }
    if !lite, clauses.first == "DROP INDEX ?" {
      return clauses.count == 2
        && ["ADD INDEX ", "ADD UNIQUE INDEX ", "ADD FULLTEXT INDEX "]
          .contains { clauses[1].hasPrefix($0) }
    }
    var allowed = ["ADD COLUMN ", "RENAME COLUMN "]
    if lite {
      allowed += ["ALTER COLUMN "]
    } else {
      allowed += [
        "MODIFY COLUMN ", "CHANGE COLUMN ", "ADD PRIMARY KEY ", "ADD CONSTRAINT ",
        "RENAME INDEX ", "ENGINE=", "CONVERT TO CHARACTER SET ", "DEFAULT CHARACTER SET ",
        "ROW_FORMAT=", "COMMENT=", "AUTO_INCREMENT=", "AVG_ROW_LENGTH=", "MIN_ROWS=",
        "MAX_ROWS=", "CHECKSUM=", "DELAY_KEY_WRITE=",
      ]
    }
    return clauses.allSatisfy { clause in allowed.contains { clause.hasPrefix($0) } }
  }
}
