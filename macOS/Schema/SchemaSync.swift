import Foundation

/// Build index clauses only from named columns and typed metadata. Expression,
/// hidden, partial and engine-specific indexes remain in the DDL viewer.
struct SyncIndex {
  let unique: Bool
  let primary: Bool
  private let parts: [String]

  init?(lite: Bool, name: String, unique: Bool, member: Int, headers: [String], rows: Cells) {
    guard let row = rows.first, !name.isEmpty, !name.utf8.contains(0) else { return nil }
    self.unique = unique
    primary = !lite && name == "PRIMARY"
    func read(_ row: [Any], _ key: String) -> String? {
      guard let col = headers.firstIndex(of: key), row.indices.contains(col), !(row[col] is NSNull)
      else { return nil }
      return cellText(row[col])
    }
    if lite {
      guard row.count >= 9, cellText(row[4]) == "c", cellText(row[5]) == "0" else { return nil }
    } else {
      guard read(row, "index_type") == "BTREE", (read(row, "visible") ?? "YES") == "YES",
        (read(row, "ignored") ?? "NO") == "NO", (read(row, "index_comment") ?? "").isEmpty,
        (read(row, "comment") ?? "").isEmpty else { return nil }
    }
    var clauses: [String] = []
    for part in rows {
      guard part.indices.contains(member), let column = part[member] as? String,
        !column.isEmpty, !column.utf8.contains(0) else { return nil }
      var item = SQL.ident(column)
      if lite {
        guard part.count >= 9, let collation = part[8] as? String,
          !collation.isEmpty, !collation.utf8.contains(0) else { return nil }
        item += " COLLATE " + SQL.ident(collation)
        if cellText(part[7]) == "1" { item += " DESC" }
      } else {
        if let prefix = read(part, "sub_part") {
          guard let length = Int(prefix), length > 0 else { return nil }
          item += "(\(length))"
        }
        guard let order = read(part, "collation"), ["A", "D"].contains(order) else { return nil }
        if order == "D" { item += " DESC" }
      }
      clauses.append(item)
    }
    parts = clauses
  }

  func statement(_ name: String, target: TableShape) throws -> String {
    let columns = " (" + parts.joined(separator: ", ") + ");"
    let sql: String
    if primary {
      sql = "ALTER TABLE " + target.target + " ADD PRIMARY KEY" + columns
    } else {
      let index = target.lite ? SQL.qualified(target.database, name) : SQL.ident(name)
      let table = target.lite ? SQL.ident(target.table) : target.target
      sql = "CREATE " + (unique ? "UNIQUE " : "") + "INDEX " + index + " ON " + table + columns
    }
    return try TableChange.alter(target, sql: sql).sql
  }
}

enum SchemaSync {
  static func accepts(_ section: SchemaSection, changes: [SchemaDelta], lite: Bool) -> Bool {
    guard !changes.isEmpty else { return false }
    switch section {
    case .columns:
      return changes.allSatisfy { change in
        change.left?.missingExpression != true && change.right?.missingExpression != true
          && (change.status == .removed || (!lite && [.changed, .moved].contains(change.status)))
      }
    case .indexes:
      return changes.allSatisfy { $0.status == .removed && $0.left?.syncIndex != nil }
    default: return false
    }
  }

  /// Re-read the source DDL only for an explicit preview. Do not derive data
  /// types, default expressions or index SQL from localized display labels.
  static func plan(section: SchemaSection, changes: [SchemaDelta], target: TableShape,
    from left: SchemaSnapshot, to right: SchemaSnapshot, ddl: String) throws -> SyncPreview
  {
    let unsupported = PierError(L("sync.unsupported"))
    guard !target.view, accepts(section, changes: changes, lite: target.lite) else { throw unsupported }
    var result = SyncPreview()
    if section == .indexes {
      for change in changes {
        guard let index = change.left?.syncIndex else { throw unsupported }
        try result.append(index.statement(change.name, target: target))
        result.inserted += 1
      }
      return result
    }
    let definitions = target.lite ? [:] : MySQLColumn.definitions(ddl)
    let sqlite = target.lite ? SQLiteDeclaration.list(ddl) : []
    var available = Set(right.entries.map { Data($0.name.utf8) })
    var preceding: String?
    var selected = Set(changes.map { Data($0.name.utf8) })
    for (i, entry) in left.entries.enumerated() {
      let name = entry.name
      let id = Data(name.utf8)
      defer { if available.contains(id) { preceding = name } }
      guard selected.remove(id) != nil else { continue }
      let adding = !available.contains(id)
      guard !name.isEmpty, !name.utf8.contains(0) else { throw unsupported }
      let definition: String
      if target.lite {
        guard adding, sqlite.indices.contains(i),
          let tail = sqliteColumn(sqlite[i], name: name) else { throw unsupported }
        definition = tail
      } else {
        // SHOW CREATE 的源会话与预览脚本的执行会话可能使用不同的转义规则。
        guard let raw = definitions[id], !raw.utf8.contains(92),
          let column = MySQLColumn(raw), let attr = column.attributes,
          !attr.extra.uppercased().contains("AUTO_INCREMENT") else { throw unsupported }
        var sql = raw
        if column.text, column.collation.isEmpty, let collation = entry.collation {
          guard collation.range(of: #"^[a-zA-Z0-9_]+\z"#, options: .regularExpression) != nil else {
            throw unsupported
          }
          sql = column.type + column.numberFlags + column.encodingClause + " COLLATE " + collation + column.tail
        }
        sql += preceding.map { " AFTER " + SQL.ident($0) } ?? " FIRST"
        definition = sql
      }
      let verb = adding ? " ADD COLUMN " : " MODIFY COLUMN "
      let statement = "ALTER TABLE " + target.target + verb + SQL.ident(name) + " " + definition + ";"
      try result.append(TableChange.alter(target, sql: statement).sql)
      if adding { result.inserted += 1 } else { result.updated += 1 }
      available.insert(id)
    }
    guard selected.isEmpty else { throw unsupported }
    return result
  }

  // A SQLite column can start with a constraint instead of a type. For existing
  // rows ADD COLUMN requires a non-NULL default when NOT NULL is specified.
  private static let sqliteDefinition: String = {
    let constraint = #"(?:CONSTRAINT|PRIMARY|NOT|NULL|UNIQUE|CHECK|DEFAULT|COLLATE|REFERENCES|GENERATED|AS)\b"#
    let type = #"(?!\#(constraint))[A-Z][A-Z0-9_]*(?:\([0-9]+(?:,\s*[0-9]+)?\))?"#
    let value = #"(?:[+-]?[0-9]+(?:\.[0-9]+)?|'(?:[^']|'')*')"#
    let nullable = #"NULL|(?:NULL\s+)?DEFAULT\s+(?:NULL|\#(value))"#
    let required = #"NOT\s+NULL\s+DEFAULT\s+\#(value)"#
    return #"(?i)^(?:\#(type)|(?:\#(type)\s+)?(?:\#(nullable)|\#(required)))\z"#
  }()

  private static func sqliteColumn(_ item: String, name: String) -> String? {
    guard let tail = SQLiteDeclaration.columnTail(item, named: name),
      tail.range(of: sqliteDefinition, options: .regularExpression) != nil,
      MySQLColumn.singleDefinition(tail, lite: true) else { return nil }
    return tail
  }
}
