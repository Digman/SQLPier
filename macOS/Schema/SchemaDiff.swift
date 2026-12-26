import Foundation

enum SchemaSection: Int, CaseIterable {
  case columns, indexes, references, triggers, ddl
  var title: String {
    switch self {
    case .columns: return L("structure.cols")
    case .indexes: return L("ui.indexes")
    case .references: return L("ui.relations")
    case .triggers: return L("ui.triggers")
    case .ddl: return "DDL"
    }
  }

  /// 仅对字段查询中明确缺少生成列表达式的错误降级，不探测版本或重试其他错误。
  func canOmitExpression(_ error: Error, shape: TableShape) -> Bool {
    guard self == .columns, !shape.lite, let error = error as? PierError else { return false }
    let text = error.message
    return text.contains("ERROR 1054 (42S22)")
      && text.range(of: "'GENERATION_EXPRESSION'", options: .caseInsensitive) != nil
  }

  func query(_ shape: TableShape, includeExpression: Bool = true) -> String? {
    if shape.view && (self == .indexes || self == .references) { return nil }
    if self == .columns {
      if shape.lite { return TableShape.sqliteFields(table: shape.table, definitions: true) }
      let db = SQL.literal(shape.database, lite: false)
      let table = SQL.literal(shape.table, lite: false)
      return """
        SELECT COLUMN_NAME,COLUMN_TYPE,COLLATION_NAME,IS_NULLABLE,COLUMN_KEY,COLUMN_DEFAULT,
               EXTRA,ORDINAL_POSITION,COLUMN_COMMENT\(includeExpression ? ",GENERATION_EXPRESSION" : "")
        FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA=\(db) AND TABLE_NAME=\(table) ORDER BY ORDINAL_POSITION
        """
    }
    if self == .references && !shape.lite {
      let db = SQL.literal(shape.database, lite: false)
      let table = SQL.literal(shape.table, lite: false)
      return """
        SELECT k.CONSTRAINT_NAME,k.COLUMN_NAME,k.REFERENCED_TABLE_NAME,k.REFERENCED_COLUMN_NAME,
               k.ORDINAL_POSITION,k.REFERENCED_TABLE_SCHEMA,r.UPDATE_RULE,r.DELETE_RULE
        FROM information_schema.KEY_COLUMN_USAGE k
        LEFT JOIN information_schema.REFERENTIAL_CONSTRAINTS r
          ON r.CONSTRAINT_SCHEMA=k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME=k.CONSTRAINT_NAME
          AND r.TABLE_NAME=k.TABLE_NAME
        WHERE k.TABLE_SCHEMA=\(db) AND k.TABLE_NAME=\(table) AND k.REFERENCED_TABLE_NAME IS NOT NULL
        ORDER BY k.CONSTRAINT_NAME,k.ORDINAL_POSITION
        """
    }
    if self == .indexes && shape.lite {
      let name = SQL.literal(shape.table, lite: true)
      return """
        SELECT i.name,i.`unique`,c.seqno,c.name,i.origin,i.partial,s.sql,c.`desc`,c.coll
        FROM pragma_index_list(\(name)) i LEFT JOIN pragma_index_xinfo(i.name) c ON c.`key`=1
        LEFT JOIN sqlite_schema s ON s.type='index' AND s.name=i.name ORDER BY i.seq,c.seqno
        """
    }
    return shape.query(rawValue)
  }
}

struct SchemaProperty: Equatable {
  let title: String
  let value: String?
  init(_ title: String, _ raw: Any) {
    self.title = title
    value = raw is NSNull ? nil : cellText(raw)
  }
  var display: String {
    guard let value else { return "NULL" }
    if value.isEmpty || value == "NULL" { return "'" + value + "'" }
    return value
  }
  static func == (a: Self, b: Self) -> Bool {
    guard a.title == b.title else { return false }
    switch (a.value, b.value) {
    case (.none, .none): return true
    case (.some(let left), .some(let right)): return left.utf8.elementsEqual(right.utf8)
    default: return false
    }
  }
}

struct SchemaEntry {
  let name: String
  var identity: Data { Data(name.utf8) }
  let ordinal: Int?
  let summary: String
  let properties: [SchemaProperty]
  var collation: String?
  var missingExpression = false
  var syncIndex: SyncIndex?
  init(_ name: String, _ summary: String, _ properties: [SchemaProperty], ordinal: Int? = nil) {
    self.name = name
    self.summary = summary
    self.properties = properties
    self.ordinal = ordinal
  }
  var label: String {
    (ordinal.map { "\($0)    " } ?? "") + summary
  }
  var details: [SchemaProperty] {
    (ordinal.map { [SchemaProperty(L("structure.ordinal"), $0)] } ?? []) + properties
  }
}

struct SchemaSnapshot {
  let entries: [SchemaEntry]
  let ddl: String
  let repeatedReferences: Bool
  init(entries: [SchemaEntry], ddl: String = "", sqliteReferences: Bool = false) throws {
    var names = Set<Data>()
    for entry in entries {
      guard !entry.name.isEmpty, names.insert(entry.identity).inserted || sqliteReferences else {
        throw PierError(L("diff.invalid"))
      }
    }
    repeatedReferences = names.count < entries.count
    self.entries = entries
    self.ddl = ddl
  }
  init(_ section: SchemaSection, shape: TableShape, columns: [String], rows: Cells) throws {
    let lite = shape.lite
    func require(_ minCount: Int) throws {
      guard rows.allSatisfy({ $0.count >= minCount }) else { throw PierError(L("diff.invalid")) }
    }
    func key(_ value: Any) throws -> String {
      guard let text = value as? String, !text.isEmpty else { throw PierError(L("diff.invalid")) }
      return text
    }
    func grouped(_ name: Int, _ order: Int) throws -> [(String, Cells)] {
      var result = [Data: Cells]()
      for row in rows {
        guard Int(cellText(row[order])) != nil else { throw PierError(L("diff.invalid")) }
        result[Data(try key(row[name]).utf8), default: []].append(row)
      }
      return result.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { name in
        (
          String(decoding: name, as: UTF8.self),
          (result[name] ?? []).sorted {
            (Int(cellText($0[order])) ?? 0) < (Int(cellText($1[order])) ?? 0)
          }
        )
      }
    }
    switch section {
    case .columns:
      try require(lite ? 5 : 9)
      guard !rows.isEmpty else { throw PierError(L("diff.invalid")) }
      var declarations = [String]()
      if lite && rows.contains(where: { $0.count > 5 && cellText($0[5]).contains("GENERATED") }) {
        guard let first = rows.first, first.count > 6, let ddl = first[6] as? String else {
          throw PierError(L("diff.invalid"))
        }
        declarations = SQLiteDeclaration.list(ddl)
        guard declarations.count >= rows.count else { throw PierError(L("diff.invalid")) }
      }
      let fields = try rows.enumerated().map { pos, row in
        let type = cellText(row[1])
        let nullable = cellText(row[lite ? 2 : 3]) == "YES"
        let keyName = cellText(row[lite ? 3 : 4])
        var properties = [
          SchemaProperty(L("ui.type"), type),
          SchemaProperty(L("structure.null"), L(nullable ? "structure.yes" : "structure.no")),
          SchemaProperty(L("structure.default"), row[lite ? 4 : 5]),
          SchemaProperty(L("structure.key"), keyName),
        ]
        if !lite {
          properties += [
            SchemaProperty(L("structure.extra"), row[6]),
            SchemaProperty(L("structure.collation"), row[2]),
            SchemaProperty(L("structure.comment"), row[8]),
          ]
        }
        if lite && row.count > 5 && cellText(row[5]).contains("GENERATED") {
          properties.append(SchemaProperty(L("structure.extra"), row[5]))
          properties.append(SchemaProperty(L("structure.definition"), declarations[pos]))
        }
        var missingExpression = false
        if !lite {
          if row.count > 9, let formula = row[9] as? String, !formula.isEmpty {
            properties.append(SchemaProperty(L("diff.expression"), formula))
          } else if cellText(row[6]).uppercased().split(separator: " ").contains("GENERATED") {
            missingExpression = true
            properties.append(SchemaProperty(L("diff.expression"), L("diff.unknownExpression")))
          }
        }
        let summary = [type, nullable ? "" : "NOT NULL", keyName].filter { !$0.isEmpty }.joined(
          separator: "  ")
        var item = SchemaEntry(try key(row[0]), summary, properties, ordinal: pos + 1)
        item.missingExpression = missingExpression
        if !lite { item.collation = row[2] as? String }
        return item
      }
      try self.init(entries: fields)
    case .indexes:
      let headers = columns.map { $0.lowercased() }
      func col(_ name: String, _ fallback: Int) -> Int { headers.firstIndex(of: name) ?? fallback }
      let name = lite ? 0 : col("key_name", 2)
      let unique = col("non_unique", 1)
      let seq = lite ? 2 : col("seq_in_index", 3)
      let member = lite ? 3 : col("column_name", 4)
      try require(max(name, unique, seq, member, lite ? 5 : 0) + 1)
      var output = [SchemaEntry]()
      for (id, group) in try grouped(name, seq) {
        guard let top = group.first else { continue }
        let isUnique = cellText(top[unique]) == (lite ? "1" : "0")
        var attrs = [
          SchemaProperty(L("structure.unique"), L(isUnique ? "structure.yes" : "structure.no"))
        ]
        if lite {
          attrs += [
            SchemaProperty(L("diff.origin"), top[4]), SchemaProperty(L("diff.partial"), top[5]),
          ]
        } else {
          for (field, label) in [
            ("index_type", "structure.algorithm"), ("visible", "diff.visible"),
            ("ignored", "diff.ignored"), ("index_comment", "structure.indexComment"),
            ("comment", "structure.comment"),
          ] {
            if let k = headers.firstIndex(of: field), top.indices.contains(k) {
              attrs.append(SchemaProperty(L(label), top[k]))
            }
          }
        }
        var members = [String]()
        for row in group {
          func optional(_ name: String) -> String? {
            guard let k = headers.firstIndex(of: name), row.indices.contains(k) else { return nil }
            return row[k] as? String
          }
          var sql =
            (row[member] as? String).map(SQL.ident) ?? optional("expression")
            ?? L("diff.expression")
          if !lite, let length = optional("sub_part") { sql += "(\(length))" }
          if !lite, optional("collation") == "D" { sql += " DESC" }
          members.append(sql)
          attrs.append(SchemaProperty("\(L("structure.column")) \(members.count)", sql))
        }
        if lite, top.count > 6, let definition = top[6] as? String {
          attrs.append(SchemaProperty(L("structure.definition"), definition))
        }
        let title = (isUnique ? "UNIQUE  " : "") + members.joined(separator: ", ")
        var item = SchemaEntry(id, title, attrs)
        item.syncIndex = SyncIndex(lite: lite, name: id, unique: isUnique, member: member,
          headers: headers, rows: group)
        output.append(item)
      }
      try self.init(entries: output)
    case .references:
      try require(8)
      var output = [SchemaEntry]()
      for (id, group) in try grouped(0, lite ? 1 : 4) {
        guard let top = group.first else { continue }
        let parents = group.map { cellText($0[lite ? 4 : 3]) }.joined(separator: ", ")
        let children = group.map { cellText($0[lite ? 3 : 1]) }.joined(separator: ", ")
        let database = lite ? "" : cellText(top[5])
        let parent = SQL.qualified(
          SQL.sameName(database, shape.database) ? "" : database, cellText(top[2]))
        let title = children + "  →  " + parent + " (" + parents + ")"
        var attrs = [
          SchemaProperty(L("structure.column"), children),
          SchemaProperty(L("structure.parent"), parent),
          SchemaProperty(L("ui.parent_column"), parents),
          SchemaProperty("ON UPDATE", top[lite ? 5 : 6]),
          SchemaProperty("ON DELETE", top[lite ? 6 : 7]),
        ]
        if lite { attrs.append(SchemaProperty("MATCH", top[7])) }
        let identity =
          lite
          ? "FK  " + group.map { SQL.ident(cellText($0[3])) }.joined(separator: ", ") + " → "
            + parent + " (" + group.map { SQL.ident(cellText($0[4])) }.joined(separator: ", ") + ")"
          : id
        output.append(SchemaEntry(identity, title, attrs))
      }
      try self.init(entries: output, sqliteReferences: lite)
    case .triggers:
      try require(lite ? 2 : 4)
      let triggers = try rows.map { row in
        let labels =
          lite ? ["structure.definition"] : ["diff.timing", "diff.event", "structure.definition"]
        let attrs = labels.enumerated().map { SchemaProperty(L($0.element), row[$0.offset + 1]) }
        let summary = lite ? cellText(row[1]) : cellText(row[1]) + " " + cellText(row[2])
        return SchemaEntry(try key(row[0]), summary, attrs)
      }
      try self.init(entries: triggers)
    case .ddl:
      try self.init(entries: [], ddl: shape.definition(["rows": rows]))
    }
  }
}

enum SchemaStatus: Int, CaseIterable {
  case same, changed, moved, added, removed, unverified
  static let filters: [Self] = [.added, .removed, .changed, .moved, .same, .unverified]
  var title: String {
    switch self {
    case .unverified: return L("diff.unverified")
    case .same: return L("diff.same")
    case .changed: return L("diff.changed")
    case .moved: return L("diff.moved")
    case .added: return L("diff.added")
    case .removed: return L("diff.removed")
    }
  }
}

struct ComparedProperty {
  let name: String
  let left: SchemaProperty?
  let right: SchemaProperty?
  var changed: Bool { left != right }

  static func align(_ left: [SchemaProperty], _ right: [SchemaProperty]) -> [Self] {
    let b = Dictionary(right.map { ($0.title, $0) }, uniquingKeysWith: { first, _ in first })
    let names = Set(left.map(\.title))
    return left.map { Self(name: $0.title, left: $0, right: b[$0.title]) }
      + right.filter { !names.contains($0.title) }.map {
        Self(name: $0.title, left: nil, right: $0)
      }
  }
}

struct SchemaDelta {
  let name: String
  let status: SchemaStatus
  let left, right: SchemaEntry?
  let leftRank, rightRank: Int?
  var details: [ComparedProperty] {
    var items = ComparedProperty.align(left?.details ?? [], right?.details ?? [])
    if left?.ordinal != nil, let leftRank, let rightRank, leftRank != rightRank {
      let key = L("diff.relative")
      items.insert(
        ComparedProperty(
          name: key, left: SchemaProperty(key, leftRank + 1),
          right: SchemaProperty(key, rightRank + 1)), at: 1)
    }
    return items
  }
  var changedFields: String {
    if status == .added { return L("diff.onlyRight") }
    if status == .removed { return L("diff.onlyLeft") }
    guard status != .same else { return "" }
    return details.filter { $0.changed || (status == .unverified && $0.name == L("diff.expression")) }
      .map(\.name).joined(separator: " · ")
  }
  func matches(_ search: String) -> Bool {
    if search.isEmpty || name.localizedCaseInsensitiveContains(search)
      || status.title.localizedCaseInsensitiveContains(search)
    {
      return true
    }
    for item in [left, right].compactMap({ $0 }) {
      if item.properties.contains(where: { $0.display.localizedCaseInsensitiveContains(search) }) {
        return true
      }
    }
    return false
  }

  /// SQLite foreign key IDs are local to each declaration. Multiple keys can
  /// share endpoints, so preserve identical actions before pairing changes.
  private static func alignReferences(_ a: [SchemaEntry], _ b: [SchemaEntry]) -> [Self] {
    let lhs = Dictionary(grouping: a, by: \.identity)
    let rhs = Dictionary(grouping: b, by: \.identity)
    var seen = Set<Data>()
    var rows = [Self]()
    for entry in a + b where seen.insert(entry.identity).inserted {
      let left = lhs[entry.identity] ?? []
      var remaining = rhs[entry.identity] ?? []
      var matches: [SchemaEntry?] = left.map { item in
        guard let i = remaining.firstIndex(where: { $0.properties == item.properties }) else {
          return nil
        }
        return remaining.remove(at: i)
      }
      var rest = remaining.makeIterator()
      for i in matches.indices where matches[i] == nil { matches[i] = rest.next() }
      while let added = rest.next() { matches.append(added) }
      for (i, target) in matches.enumerated() {
        let source = i < left.count ? left[i] : nil
        let status: SchemaStatus
        if let source, let target {
          status = source.properties == target.properties ? .same : .changed
        } else {
          status = source == nil ? .added : .removed
        }
        let label = i == 0 ? entry.name : "\(entry.name) · \(i+1)"
        rows.append(
          Self(
            name: label, status: status, left: source, right: target,
            leftRank: nil, rightRank: nil))
      }
    }
    return rows
  }

  /// Compare the relative order of surviving columns. An inserted column must
  /// not turn all the following columns into apparent moves.
  static func align(_ a: SchemaSnapshot, _ b: SchemaSnapshot) -> [Self] {
    if a.repeatedReferences || b.repeatedReferences { return alignReferences(a.entries, b.entries) }
    let lhs = Dictionary(uniqueKeysWithValues: a.entries.map { ($0.identity, $0) })
    let rhs = Dictionary(uniqueKeysWithValues: b.entries.map { ($0.identity, $0) })
    func ranks(_ names: [SchemaEntry], other: [Data: SchemaEntry]) -> [Data: Int] {
      Dictionary(
        uniqueKeysWithValues: names.filter { other[$0.identity] != nil }.enumerated().map {
          ($0.element.identity, $0.offset)
        })
    }
    let before = ranks(a.entries, other: rhs)
    let after = ranks(b.entries, other: lhs)
    let order = a.entries.map(\.identity) + b.entries.filter { lhs[$0.identity] == nil }.map(\.identity)
    return order.map { name in
      let left = lhs[name]
      let right = rhs[name]
      let status: SchemaStatus
      if let left, let right {
        if left.missingExpression || right.missingExpression {
          status = .unverified
        } else if left.properties != right.properties {
          status = .changed
        } else if left.ordinal != nil && before[name] != after[name] {
          status = .moved
        } else {
          status = .same
        }
      } else {
        status = left == nil ? .added : .removed
      }
      return Self(
        name: String(decoding: name, as: UTF8.self), status: status, left: left, right: right, leftRank: before[name],
        rightRank: after[name])
    }
  }

  static func report(_ rows: [Self], left: String, right: String) -> String {
    func row(_ cells: [String]) -> String {
      cells.map {
        $0.replacingOccurrences(of: "\t", with: "\\t").replacingOccurrences(of: "\n", with: "\\n")
          .replacingOccurrences(of: "\r", with: "\\r")
      }.joined(separator: "\t")
    }
    var lines = [row([L("diff.status"), L("ui.name"), L("diff.property"), left, right])]
    for entry in rows {
      for detail in entry.details where entry.status == .same || entry.status == .unverified || detail.changed {
        lines.append(
          row([
            entry.status.title, entry.name, detail.name, detail.left?.display ?? "—",
            detail.right?.display ?? "—",
          ]))
      }
    }
    return lines.joined(separator: "\n")
  }
}

/// sqlite_schema stores the full CREATE text. Split its outer declaration list
/// without treating commas in expressions, comments or quoted names as fields.
enum SQLiteDeclaration {
  // Non-ASCII spaces are valid parts of unquoted SQLite identifiers.
  private static let spaces = CharacterSet(charactersIn: " \t\n\r\u{0c}")

  /// Match one identifier. A bare name must not consume the start of the declared type.
  static func columnTail(_ item: String, named name: String) -> String? {
    guard let first = item.unicodeScalars.first else { return nil }
    let token: String
    switch first {
    case "[":
      guard !name.utf8.contains(93) else { return nil }
      token = "[" + name + "]"
    case "\"", "'", "`":
      let quote = String(first)
      token = quote + name.replacingOccurrences(of: quote, with: quote + quote, options: .literal) + quote
    default:
      guard name.utf16.allSatisfy({ $0 >= 128 || SQLLex.isName($0) }) else { return nil }
      token = name
    }
    guard item.utf8.starts(with: token.utf8) else { return nil }
    let tail = item.unicodeScalars.dropFirst(token.unicodeScalars.count)
    guard tail.isEmpty || tail.first.map(spaces.contains) == true else { return nil }
    return String(tail.drop(while: spaces.contains))
  }

  static func list(_ sql: String) -> [String] {
    let chars = Array(sql.utf8)
    var result = [String]()
    var depth = 0
    var start = 0
    var pos = 0
    var quote: UInt8 = 0
    func record(_ end: Int) {
      result.append(
        String(decoding: chars[start..<end], as: UTF8.self).trimmingCharacters(
          in: spaces))
    }
    while pos < chars.count {
      let value = chars[pos]
      let next: UInt8 = pos + 1 < chars.count ? chars[pos + 1] : 0
      defer { pos += 1 }
      if quote != 0 {
        if value == quote {
          if next == quote && quote != 93 { pos += 1 } else { quote = 0 }
        }
        continue
      }
      if value == 45 && next == 45 {
        while pos < chars.count && chars[pos] != 10 { pos += 1 }
        continue
      }
      if value == 47 && next == 42 {
        pos += 2
        while pos + 1 < chars.count && !(chars[pos] == 42 && chars[pos + 1] == 47) { pos += 1 }
        pos += 1
        continue
      }
      switch value {
      case 39, 34, 96: quote = value
      case 91: quote = 93
      case 40:
        depth += 1
        if depth == 1 { start = pos + 1 }
      case 41:
        if depth == 1 {
          record(pos)
          return result
        }
        depth -= 1
      case 44 where depth == 1:
        record(pos)
        start = pos + 1
      default: break
      }
    }
    return []
  }
}
