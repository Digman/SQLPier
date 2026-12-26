import Foundation

/// A cursor is valid only for adjacent pages of one typed, unchanged result.
/// Explicit jumps and unsupported value types retain the offset query.
struct TableNavigation {
  let order: String
  let predicate: String?
  let backwards: Bool

  static func make(_ next: TablePreviewRequest, fields: Cells, from page: TablePreview?) -> Self? {
    let lite = next.shape.lite
    guard !next.shape.view, !fields.isEmpty,
      fields.allSatisfy({ $0.count >= (lite ? 5 : 6) && $0[0] is String && $0[1] is String })
    else { return nil }
    let names = fields.map { cellText($0[0]) }
    var keys = fields.indices.filter { cellText(fields[$0][3]) == "PRI" }
    // MySQL SHOW COLUMNS marks an individually unique key as UNI. Nullable
    // unique keys allow multiple NULL rows, so they are not a tie breaker.
    if keys.isEmpty, !lite,
      let i = fields.indices.first(where: {
        cellText(fields[$0][3]) == "UNI" && cellText(fields[$0][2]) == "NO"
      }) { keys = [i] }
    guard !keys.isEmpty else { return nil }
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
    if lite && !keys.allSatisfy({ i in
      cellText(fields[i][2]) == "1" || page.rowIDColumn == i
    }) { return fallback }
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
