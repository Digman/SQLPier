import Foundation

/// 表信息只保留当前对象。用原始 UTF-8 区分数据库允许同时存在的同形名称。
struct InfoTarget: Equatable {
  let connection: String
  let revision: Int
  let refresh: Int
  let shape: TableShape

  static func == (a: Self, b: Self) -> Bool {
    a.connection == b.connection && a.revision == b.revision && a.refresh == b.refresh
      && a.shape.lite == b.shape.lite && a.shape.view == b.shape.view
      && SQL.sameName(a.shape.database, b.shape.database) && SQL.sameName(a.shape.table, b.shape.table)
  }
}

enum InfoSection: CaseIterable {
  case fields, indexes, references, ddl, comment

  func query(_ shape: TableShape) -> String? {
    switch self {
    case .fields: return shape.query(0)
    case .indexes: return SchemaSection.indexes.query(shape)
    case .references: return SchemaSection.references.query(shape)
    case .ddl: return shape.query(4)
    case .comment:
      guard !shape.view, !shape.lite else { return nil }
      return "SELECT TABLE_COMMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA="
        + SQL.literal(shape.database, lite: false) + " AND TABLE_NAME=" + SQL.literal(shape.table, lite: false)
        + " AND TABLE_TYPE='BASE TABLE'"
    }
  }

  var title: String {
    switch self {
    case .fields: return L("structure.cols")
    case .indexes: return L("ui.indexes")
    case .references: return L("ui.relations")
    case .ddl: return "DDL"
    case .comment: return L("options.comment")
    }
  }
}

struct InfoIndex {
  let name: String
  let kind: String
  let symbol: String
  let members: [String]
  let columns: [String]
  let method: String
  let definition: String?
  var list: String { members.joined(separator: ", ") }
  var columnList: String? { members.count == columns.count ? columns.map(SQL.ident).joined(separator: ", ") : nil }
  var row: [Any] { [name, kind, list, method] }
}

/// 只解析服务器实际返回的信息。缺失、截断或不连续的结果不能当成“没有索引”。
struct TableInfo {
  let shape: TableShape
  var fields: Cells = []
  var indexes = [InfoIndex]()
  var references: Cells = []
  var ddl = ""
  var comment = ""
  var loaded = Set<InfoSection>()
  var errors = [InfoSection: String]()

  var fieldTitles: [String] {
    var keys = ["ui.column", "ui.type", "structure.null", "structure.key", "structure.default", "structure.extra"]
    if !shape.lite { keys.append("structure.comment") }
    return keys.map { L($0) }
  }

  mutating func accept(_ value: Any, for section: InfoSection) throws {
    let failure = PierError(L("ui.invalid_result"))
    guard let data = value as? Object, let rows = data["rows"] as? Cells, !data.columns.isEmpty,
      data.str("error").isEmpty, rows.allSatisfy({ $0.count == data.columns.count })
    else { throw failure }
    guard !data.flag("truncated") else { throw PierError(L("catalog.partial")) }
    switch section {
    case .fields:
      let keys = data.columns.map { $0.lowercased() }
      let selected = ["field", "type", "null", "key", "default", "extra", "comment"]
      let order = shape.lite ? Array(0..<6) : selected.compactMap { keys.firstIndex(of: $0) }
      guard !rows.isEmpty, order.count == fieldTitles.count, data.columns.count >= order.count else { throw failure }
      var names = Set<Data>()
      fields = try rows.map { row in
        let values = order.map { row[$0] }
        guard let name = values[0] as? String, !name.isEmpty, names.insert(Data(name.utf8)).inserted,
          values[1] is String else { throw failure }
        return values
      }
    case .indexes:
      indexes = try Self.groupIndexes(data, lite: shape.lite)
    case .references:
      let snapshot = try SchemaSnapshot(.references, shape: shape, columns: data.columns, rows: rows)
      references = snapshot.entries.map { entry in
        let details = entry.properties.map { $0.value ?? "—" }
        return (shape.lite ? [] : [entry.name]) + Array(details.prefix(5))
      }
    case .comment:
      guard rows.count == 1, rows[0].count == 1, let text = rows[0][0] as? String else { throw failure }
      comment = text
    case .ddl:
      ddl = try shape.definition(data)
    }
    loaded.insert(section)
    errors[section] = nil
  }

  mutating func clear(_ section: InfoSection) {
    loaded.remove(section)
    switch section {
    case .fields: fields = []
    case .indexes: indexes = []
    case .references: references = []
    case .ddl: ddl = ""
    case .comment: comment = ""
    }
  }

  func sameSection(_ section: InfoSection, as other: Self) -> Bool {
    switch section {
    case .fields: return SchemaStore.sameRows(fields, other.fields)
    case .indexes:
      return indexes.count == other.indexes.count && zip(indexes, other.indexes).allSatisfy { a, b in
        SQL.sameName(a.name, b.name) && a.kind == b.kind && SQL.sameName(a.method, b.method)
          && a.members.elementsEqual(b.members, by: SQL.sameName) && a.columns.elementsEqual(b.columns, by: SQL.sameName)
          && a.definition.map({ Data($0.utf8) }) == b.definition.map({ Data($0.utf8) })
      }
    case .references: return SchemaStore.sameRows(references, other.references)
    case .ddl: return SQL.sameName(ddl, other.ddl)
    case .comment: return SQL.sameName(comment, other.comment)
    }
  }

  /// SQLite 的 INTEGER PRIMARY KEY 可以只是 rowid 别名，不伪造物理索引。
  private static func groupIndexes(_ data: Object, lite: Bool) throws -> [InfoIndex] {
    let failure = PierError(L("ui.invalid_result"))
    let headers = data.columns.map { $0.lowercased() }
    let required = lite ? ["name", "unique", "seqno", "name", "origin", "partial", "sql", "desc", "coll"]
      : ["key_name", "non_unique", "seq_in_index", "column_name"]
    if lite {
      guard headers == required else { throw failure }
    } else {
      guard Set(headers).count == headers.count, required.allSatisfy(headers.contains) else { throw failure }
    }
    let order = lite ? [0, 1, 2, 3] : required.compactMap { headers.firstIndex(of: $0) }
    let method = headers.firstIndex(of: "index_type"), length = headers.firstIndex(of: "sub_part")
    let direction = headers.firstIndex(of: "collation"), expression = headers.firstIndex(of: "expression")
    var groups = [Data: [Int: [Any]]](), names = [String]()
    for row in data.rows {
      guard let name = row[order[0]] as? String, !name.isEmpty,
        let seq = Int(cellText(row[order[2]])), seq >= (lite ? 0 : 1) else { throw failure }
      let key = Data(name.utf8)
      if groups[key] == nil { names.append(name) }
      guard groups[key, default: [:]].updateValue(row, forKey: seq) == nil else { throw failure }
    }
    return try names.map { name in
      let start = lite ? 0 : 1
      guard let parts = groups[Data(name.utf8)], let first = parts[start] else { throw failure }
      let bit = cellText(first[order[1]])
      guard bit == "0" || bit == "1" else { throw failure }
      let unique = bit == (lite ? "1" : "0")
      let algorithm = method.flatMap { first[$0] as? String } ?? ""
      let primary = lite ? cellText(first[4]) == "pk" : name == "PRIMARY"
      var kind = L(primary ? "index.primary" : unique ? "index.unique" : "index.regular")
      if algorithm == "FULLTEXT" { kind = L("index.fulltext") }
      if algorithm == "SPATIAL" { kind = L("info.spatial") }
      if lite && cellText(first[5]) == "1" { kind += " · " + L("structure.partial") }
      let definition = lite ? first[6] as? String : nil
      lazy var expressions = definition.map(SQLiteDeclaration.list) ?? []
      var members = [String](), columns = [String]()
      for i in 0..<parts.count {
        guard let part = parts[start + i], cellText(part[order[1]]) == bit else { throw failure }
        var item: String
        if let column = part[order[3]] as? String, !column.isEmpty {
          columns.append(column)
          item = SQL.ident(column)
        } else if lite {
          guard expressions.count == parts.count else { throw failure }
          members.append(expressions[i])
          continue
        } else if let expression, let text = part[expression] as? String, !text.isEmpty {
          item = text
        } else { throw failure }
        if let length, !(part[length] is NSNull) {
          guard let prefix = Int(cellText(part[length])), prefix > 0 else { throw failure }
          item += "(\(prefix))"
        }
        if lite ? cellText(part[7]) == "1" : direction.map({ cellText(part[$0]) == "D" }) == true {
          item += " DESC"
        }
        members.append(item)
      }
      let symbol = primary ? "key.fill" : unique ? "checkmark.seal" : "list.bullet"
      return InfoIndex(name: name, kind: kind, symbol: symbol, members: members, columns: columns,
        method: algorithm, definition: definition)
    }
  }

  func columnDefinition(_ name: String) -> String? {
    guard !shape.view, !ddl.isEmpty else { return nil }
    if !shape.lite { return shape.columnDefinition(name, ddl: ddl).map { SQL.ident(name) + " " + $0 } }
    let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    let matches = SQLiteDeclaration.list(ddl).filter { line in
      [SQL.ident(name), quoted, "[" + name + "]", name].contains { prefix in
        line.utf8.starts(with: prefix.utf8) && (line.utf8.count == prefix.utf8.count
          || line.dropFirst(prefix.count).first?.isWhitespace == true)
      }
    }
    return matches.count == 1 ? matches[0] : nil
  }
}
