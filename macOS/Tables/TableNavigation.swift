import Foundation

/// SHOW COLUMNS 的 UNI/MUL 只能提示存在索引。候选键必须来自同一个完整、
/// 非空、无前缀和表达式的唯一索引。SQLite 的部分索引不能定位任意一行。
enum RowKey {
  static func primary(_ fields: Cells) -> [Int] {
    fields.indices.filter { fields[$0].count > 3 && cellText(fields[$0][3]) == "PRI" }
  }

  static func needsIndexes(_ fields: Cells, lite: Bool) -> Bool {
    !fields.isEmpty && primary(fields).isEmpty && (lite || fields.contains {
      $0.count > 3 && ["UNI", "MUL"].contains(cellText($0[3]))
    })
  }

  static func unique(_ fields: Cells, indexes: Cells, shape: TableShape) -> [Int] {
    let lite = shape.lite
    guard !shape.view, needsIndexes(fields, lite: lite),
      indexes.allSatisfy({ $0.count >= (lite ? 6 : 11) && $0[lite ? 0 : 2] is String })
    else { return [] }
    var names = [Data: Int]()
    for (index, field) in fields.enumerated() {
      guard field.count >= (lite ? 5 : 6), let name = field[0] as? String, !name.isEmpty,
        names.updateValue(index, forKey: Data(name.utf8)) == nil else { return [] }
    }
    let groups = Dictionary(grouping: indexes) { Data(cellText($0[lite ? 0 : 2]).utf8) }
    var best = [Int]()
    for name in groups.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      guard !name.isEmpty, let rows = groups[name], best.isEmpty || rows.count < best.count else { continue }
      var columns = [Int](repeating: -1, count: rows.count)
      for row in rows {
        guard cellText(row[1]) == (lite ? "1" : "0"),
          let position = Int(cellText(row[lite ? 2 : 3])), position >= (lite ? 0 : 1),
          let column = row[lite ? 3 : 4] as? String, let i = names[Data(column.utf8)],
          cellText(fields[i][2]) == (lite ? "1" : "NO") else { break }
        let slot = lite ? position : position - 1
        guard columns.indices.contains(slot), columns[slot] == -1 else { break }
        if lite {
          guard cellText(row[5]) == "0" else { break }
        } else {
          guard SQL.sameName(row[0] as? String, shape.table), row[7] is NSNull,
            ["BTREE", "HASH"].contains(cellText(row[10]).uppercased()),
            row.count < 15 || row[14] is NSNull else { break }
        }
        columns[slot] = i
      }
      if !columns.contains(-1), Set(columns).count == columns.count { best = columns }
    }
    return best
  }
}

/// 读结构可共享。写前始终在实际租约重新核实字段和用于定位的唯一索引。
struct RowVerification {
  let shape: TableShape
  let fields: Cells
  let keys: [Int]

  func query(_ step: Int) -> String? {
    if step == 0 { return shape.editFieldsSQL }
    return step == 1 && !keys.isEmpty && RowKey.primary(fields).isEmpty ? shape.query(1) : nil
  }

  func matches(_ rows: Cells, step: Int) -> Bool {
    if step == 1 { return !keys.isEmpty && RowKey.unique(fields, indexes: rows, shape: shape) == keys }
    return fields.elementsEqual(rows) { first, second in
      first.elementsEqual(second) { FieldValue($0) == FieldValue($1) }
    }
  }
}

/// A cursor is valid only for adjacent pages of one typed, unchanged result.
/// Explicit jumps and unsupported value types retain the offset query.
struct TableNavigation {
  let order: String
  let predicate: String?
  let backwards: Bool

  static func make(_ next: TablePreviewRequest, fields: Cells, from page: TablePreview?,
    uniqueKey: [Int] = []) -> Self?
  {
    let lite = next.shape.lite
    guard !next.shape.view, !fields.isEmpty,
      fields.allSatisfy({ $0.count >= (lite ? 5 : 6) && $0[0] is String && $0[1] is String })
    else { return nil }
    let names = fields.map { cellText($0[0]) }
    let primary = RowKey.primary(fields)
    let keys = primary.isEmpty ? uniqueKey : primary
    guard !keys.isEmpty, keys.allSatisfy(fields.indices.contains) else { return nil }
    var terms = next.sort.terms
    for k in keys where next.sort.position(names[k]) == nil {
      terms.append(TableSort.Term(column: names[k], ascending: true))
    }
    func order(reverse: Bool) -> String {
      " ORDER BY " + terms.map {
        SQL.ident($0.column) + ($0.ascending != reverse ? " ASC" : " DESC")
      }.joined(separator: ", ")
    }
    let fallback = Self(order: order(reverse: false), predicate: nil, backwards: false)
    guard let page, page.typed, page.catalogState == .current,
      page.request.sameObject(next.shape, revision: next.revision, refresh: next.refresh),
      names.elementsEqual(page.columns, by: SQL.sameName),
      next.sort == page.request.sort, next.filter == page.request.filter,
      next.limit == page.request.limit, abs(next.offset - page.request.offset) == next.limit,
      page.request.navigation != nil, terms.count <= 12
    else { return fallback }

    let backwards = next.offset < page.request.offset
    guard (backwards || page.more), let row = backwards ? page.rows.first : page.rows.last,
      row.count == fields.count
    else { return fallback }
    // SQLite rowid tables can declare nullable primary keys. The extra
    // metadata column identifies a real INTEGER PRIMARY KEY alias.
    if lite && (primary.isEmpty || !keys.allSatisfy({ i in
      cellText(fields[i][2]) == "1" || page.rowIDColumn == i
    })) { return fallback }
    var equals = [String](), after = [String]()
    for term in terms {
      guard let index = names.firstIndex(where: { SQL.sameName($0, term.column) }) else { return fallback }
      let key = SQL.ident(term.column), value = row[index]
      let ascending = term.ascending != backwards
      let match: String
      let compare: String?
      if value is NSNull {
        guard !keys.contains(index) else { return fallback }
        compare = ascending ? key + " IS NOT NULL" : nil
        match = key + " IS NULL"
      } else {
        guard let literal = exact(value, type: cellText(fields[index][1]), lite: lite) else {
          return fallback
        }
        compare = ascending ? "\(key) > \(literal)" : "(\(key) < \(literal) OR \(key) IS NULL)"
        match = "\(key) = \(literal)"
      }
      if let compare { after.append("(" + (equals + [compare]).joined(separator: " AND ") + ")") }
      equals.append(match)
    }
    guard !after.isEmpty else { return fallback }
    let predicate = "(" + after.joined(separator: " OR ") + ")"
    guard predicate.utf8.count <= 64 * 1024 else { return fallback }
    return Self(order: order(reverse: backwards), predicate: predicate, backwards: backwards)
  }

  private static func exact(_ value: Any, type: String, lite: Bool) -> String? {
    if lite, let number = value as? SQLiteNumber {
      guard case .integer(let i) = number else { return nil }
      return String(i)
    }
    guard let text = value as? String, text.utf8.count <= 512,
      !text.utf8.contains(92), !text.utf8.contains(0) else { return nil }
    if !lite {
      let name = type.lowercased().prefix(while: { $0.isLetter })
      switch name {
      case "tinyint", "smallint", "mediumint", "int", "integer", "bigint":
        if let n = Int64(text) { return String(n) }
        if let n = UInt64(text) { return String(n) }
        return nil
      case "char", "varchar", "date", "datetime", "time", "timestamp": break
      default: return nil
      }
    }
    return SQL.literal(text, lite: lite)
  }
}

extension TableShape {
  var editFieldsSQL: String {
    lite ? Self.sqliteFields(table: table, raw: true) : "SHOW COLUMNS FROM " + target
  }
}

extension TablePreviewRequest {
  var columnMetadataQuery: String {
    if !shape.lite { return shape.editFieldsSQL }
    let name = SQL.literal(shape.table, lite: true)
    return """
      SELECT x.name, x.type, x.\(SQL.ident("notnull")),
        CASE WHEN x.pk > 0 THEN 'PRI' ELSE '' END, x.dflt_value,
        CASE x.hidden WHEN 2 THEN 'VIRTUAL GENERATED' WHEN 3 THEN 'STORED GENERATED' ELSE '' END,
        CASE WHEN x.pk=1 AND UPPER(x.type)='INTEGER'
          AND NOT EXISTS (SELECT 1 FROM pragma_index_list(\(name)) WHERE origin='pk')
          THEN 1 ELSE 0 END
      FROM pragma_table_xinfo(\(name)) x WHERE x.hidden<>1 ORDER BY x.cid
      """
  }
}
