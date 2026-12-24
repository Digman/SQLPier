import Foundation

/// One metadata statement per export. The selected database is bound by
/// CatalogReader, never interpolated into these statements. The first four
/// values identify the object, section, group and order within the group.
struct SchemaDocument {
  static func sql(lite: Bool) -> String {
    if lite {
      return """
        SELECT s.name AS sp_object, 0 AS sp_section, '' AS sp_part, c.cid + 1 AS sp_position,
          s.type, c.name, c.type,
          CASE WHEN c.`notnull` OR (c.pk=1 AND UPPER(c.type)='INTEGER'
            AND NOT EXISTS (SELECT 1 FROM pragma_index_list(s.name, 'main') WHERE origin='pk'))
            THEN 'NO' ELSE 'YES' END,
          CASE WHEN c.pk>0 THEN c.pk ELSE NULL END, c.dflt_value, c.hidden, NULL, NULL
        FROM main.sqlite_schema AS s JOIN pragma_table_xinfo(s.name, 'main') AS c
        WHERE s.type IN ('table','view') AND s.name NOT GLOB 'sqlite_*'
        UNION ALL
        SELECT s.name, 1, i.name, x.seqno + 1,
          x.name, i.`unique`, i.origin, NULL, NULL, NULL, i.partial, NULL, NULL
        FROM main.sqlite_schema AS s JOIN pragma_index_list(s.name, 'main') AS i
          JOIN pragma_index_info(i.name, 'main') AS x
        WHERE s.type='table' AND s.name NOT GLOB 'sqlite_*'
        UNION ALL
        SELECT s.name, 2, f.id, f.seq + 1,
          f.`from`, 'main', f.`table`, f.`to`, f.on_update, f.on_delete, NULL, NULL, NULL
        FROM main.sqlite_schema AS s JOIN pragma_foreign_key_list(s.name, 'main') AS f
        WHERE s.type='table' AND s.name NOT GLOB 'sqlite_*'
        ORDER BY sp_object COLLATE BINARY, sp_section, sp_part COLLATE BINARY, sp_position
        """
    }
    return """
      SELECT c.TABLE_NAME AS sp_object, 0 AS sp_section, '' AS sp_part, c.ORDINAL_POSITION AS sp_position,
        t.TABLE_TYPE, c.COLUMN_NAME, c.COLUMN_TYPE, c.IS_NULLABLE, c.COLUMN_KEY,
        c.COLUMN_DEFAULT, c.EXTRA, c.COLUMN_COMMENT, c.COLLATION_NAME
      FROM information_schema.COLUMNS AS c JOIN information_schema.TABLES AS t
        ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
      WHERE c.TABLE_SCHEMA = DATABASE()
      UNION ALL
      SELECT i.TABLE_NAME, 1, i.INDEX_NAME, i.SEQ_IN_INDEX,
        i.COLUMN_NAME, 1 - i.NON_UNIQUE, i.INDEX_TYPE, i.SUB_PART, i.COLLATION,
        i.INDEX_COMMENT, NULL, NULL, NULL
      FROM information_schema.STATISTICS AS i WHERE i.TABLE_SCHEMA = DATABASE()
      UNION ALL
      SELECT k.TABLE_NAME, 2, k.CONSTRAINT_NAME, k.ORDINAL_POSITION,
        k.COLUMN_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME, k.REFERENCED_COLUMN_NAME,
        r.UPDATE_RULE, r.DELETE_RULE, NULL, NULL, NULL
      FROM information_schema.KEY_COLUMN_USAGE AS k LEFT JOIN information_schema.REFERENTIAL_CONSTRAINTS AS r
        ON r.CONSTRAINT_SCHEMA=k.CONSTRAINT_SCHEMA AND r.TABLE_NAME=k.TABLE_NAME AND r.CONSTRAINT_NAME=k.CONSTRAINT_NAME
      WHERE k.TABLE_SCHEMA = DATABASE() AND k.REFERENCED_TABLE_NAME IS NOT NULL
      ORDER BY BINARY sp_object, sp_section, BINARY sp_part, sp_position
      """
  }

  private struct Relation {
    let name: String
    let view: Bool
    var columns = [[String?]]()
    var indexes = [[String?]]()
    var references = [[String?]]()
  }

  let database: String
  let lite: Bool
  private var objects = [Relation]()
  private var names = Set<Data>()
  private(set) var count = 0
  private(set) var columnCount = 0
  private var bytes = 0
  private var previousSection = 0
  private var previousGroup = ""
  private var previousPosition = 0

  init(database: String, lite: Bool) {
    self.database = database
    self.lite = lite
  }

  private static var incomplete: PierError { PierError(L("schema.incomplete")) }

  mutating func append(_ page: Cells) throws {
    guard page.count <= 100_000 - count else { throw PierError(L("schema.limited")) }
    for raw in page {
      guard raw.count == 13 else { throw Self.incomplete }
      let cells: [String?] = try raw.map { item in
        if item is NSNull { return nil }
        guard let value = item as? String else { throw Self.incomplete }
        bytes += value.utf8.count
        guard bytes <= 24 << 20 else { throw PierError(L("schema.limited")) }
        return value
      }
      guard let name = cells[0], let section = Int(cells[1] ?? ""), (0...2).contains(section),
        let group = cells[2], let position = Int(cells[3] ?? ""), position > 0
      else { throw Self.incomplete }
      if !SQL.sameName(objects.last?.name, name) {
        guard section == 0, let kind = cells[4], names.insert(Data(name.utf8)).inserted
        else { throw Self.incomplete }
        objects.append(Relation(name: name, view: kind.uppercased().contains("VIEW")))
        previousSection = 0
        previousPosition = 0
        previousGroup = ""
      }
      guard section >= previousSection else { throw Self.incomplete }
      if previousSection != section || !SQL.sameName(previousGroup, group) {
        previousPosition = 0
      }
      guard position > previousPosition else { throw Self.incomplete }
      previousPosition = position
      previousGroup = group
      previousSection = section
      let n = objects.count - 1
      switch section {
      case 0:
        guard let column = cells[5], let nullable = cells[7], ["YES", "NO"].contains(nullable)
        else { throw Self.incomplete }
        let pk = cells[8].map { lite ? "PK · " + $0 : $0 }
        let extra: String?
        if lite {
          switch cells[10] {
          case "0": extra = nil
          case "1": extra = L("schema.hidden")
          case "2": extra = L("schema.virtual")
          case "3": extra = L("schema.stored")
          default: throw Self.incomplete
          }
        } else {
          extra = cells[10]
        }
        objects[n].columns.append([
          cells[3], column, cells[6], L(nullable == "YES" ? "structure.yes" : "structure.no"),
          pk, cells[9], extra, cells[12], cells[11],
        ])
        columnCount += 1
      case 1:
        guard let unique = cells[5], ["0", "1"].contains(unique) else { throw Self.incomplete }
        let direction = cells[8].map { $0 == "A" ? "ASC" : $0 == "D" ? "DESC" : $0 }
        let kind = cells[6].map {
          lite ? ($0 == "pk" ? "PRIMARY" : $0 == "u" ? "UNIQUE" : "INDEX") : $0
        }
        objects[n].indexes.append([
          group, cells[3], cells[4] ?? L("schema.expression"),
          L(unique == "1" ? "structure.yes" : "structure.no"),
          kind, cells[7], direction, cells[10] == "1" ? L("schema.partial") : cells[9],
        ])
      default:
        guard cells[4] != nil, cells[6] != nil else { throw Self.incomplete }
        objects[n].references.append([
          lite ? "FK · " + group : group, cells[3], cells[4], cells[5], cells[6],
          cells[7] ?? (lite ? "PRIMARY KEY" : nil), cells[8], cells[9],
        ])
      }
      count += 1
    }
  }
}

extension SchemaDocument {
  /// Values from the server are only inserted in escaped text nodes. Fragment
  /// identifiers use local ordinals, independent of collation and object names.
  func render(progress: Progress, write: (Data) throws -> Void) throws {
    if progress.isCancelled { throw CancellationError() }
    guard !objects.isEmpty else { throw PierError(L("schema.none")) }
    let escape = ResultFile.escape
    let language = Language.current.locale.filter {
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
    }
    let views = objects.lazy.filter(\.view).count
    let stats = L(
      "schema.totals",
      [
        "tables": String(objects.count - views), "views": String(views),
        "columns": String(columnCount),
      ])
    var buffer = Data()
    func emit(_ value: String) throws {
      if progress.isCancelled { throw CancellationError() }
      buffer.append(contentsOf: value.utf8)
      if buffer.count >= 128 << 10 {
        try write(buffer)
        buffer.removeAll(keepingCapacity: true)
      }
    }
    func table(_ label: String, _ headers: [String], _ rows: [[String?]]) throws {
      guard !rows.isEmpty else { return }
      let caption = escape(L(label))
      try emit(
        "<div class=\"scroll\"><table><caption>\(caption) · \(rows.count)</caption><thead><tr>")
      for key in headers {
        let value = key.hasPrefix("ON ") ? key : L(key)
        try emit("<th scope=\"col\">\(escape(value))</th>")
      }
      try emit("</tr></thead><tbody>")
      for row in rows {
        try autoreleasepool {
          var html = "<tr>"
          for item in row {
            if let item {
              html +=
                "<td>" + (item.isEmpty ? "<span class=\"empty\">''</span>" : escape(item)) + "</td>"
            } else {
              html += "<td class=\"empty\">—</td>"
            }
          }
          try emit(html + "</tr>\n")
        }
      }
      try emit("</tbody></table></div>")
    }
    try emit(
      """
      <!doctype html><html lang="\(language)"><head><meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>\(escape(database)) · \(escape(L("schema.title"))) · SQLPier</title>
      <style>
      :root{color-scheme:light dark;--bg:#f6f8fc;--paper:white;--ink:#132445;--hint:#50607a;--rule:#dbe3ee;--brand:#164ecb;--accent:#04796e}
      @media(prefers-color-scheme:dark){:root{--bg:#10151f;--paper:#192231;--ink:#e5edff;--hint:#a6b5cf;--rule:#354256;--brand:#95b9ff;--accent:#64dac8}}
      *{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.5 -apple-system,BlinkMacSystemFont,system-ui,sans-serif}
      main{max-width:1280px;margin:auto;padding:32px clamp(12px,4vw,48px)}
      header{border-top:4px solid var(--brand);padding-top:20px}
      a{color:var(--brand);text-decoration:none}a:hover,a:focus-visible{text-decoration:underline}
      p,small,.empty{color:var(--hint)}strong,b{color:var(--accent)}
      h1,h2{line-height:1.25;margin:12px 0;overflow-wrap:anywhere;white-space:pre-wrap}
      h1{font-size:32px}h2{font-size:19px}
      nav{padding-bottom:16px}nav ol{padding-inline-start:24px;columns:220px;column-gap:36px}
      nav li{break-inside:avoid;color:var(--hint);padding:3px;overflow-wrap:anywhere;white-space:pre-wrap}
      section{scroll-margin-top:16px;border-radius:14px;margin:14px 0;padding:20px;background:var(--paper);border:1px solid var(--rule)}
      section:target{border-color:var(--brand)}.head{display:flex;align-items:baseline;justify-content:space-between;gap:15px}
      .head a{flex-shrink:0}b{margin-right:12px;font-size:13px}.scroll{overflow:auto;padding-bottom:4px}
      caption{text-align:left;color:var(--hint);font-weight:600;padding:8px 0}
      table{border-collapse:collapse;text-align:left;width:100%;font-size:13px}
      th{background:var(--bg);font-weight:600;white-space:nowrap}td,th{vertical-align:top;border-bottom:1px solid var(--rule);padding:7px 9px}
      td{font:12.5px/1.55 ui-monospace,monospace;white-space:pre-wrap;word-break:normal;overflow-wrap:anywhere;min-width:60px;max-width:420px;unicode-bidi:plaintext}
      tr:hover{background:var(--bg)}.empty{font-style:italic}
      @media print{body{background:white;color:black}main{padding:0}section{break-before:page;padding:0;border:0}
      .scroll{overflow:visible}tr{break-inside:avoid}td,th{padding:3px;min-width:0;font-size:9px;white-space:normal}a{color:inherit}}
      </style></head><body><main id="top"><header><strong>SQLPier</strong> · \(escape(L("schema.title")))
      <h1>\(escape(database))</h1>\(escape(stats))<p>\(escape(L("schema.legend")))</p></header>
      <nav><h2>\(escape(L("schema.toc")))</h2><ol>
      """)
    for (i, object) in objects.enumerated() {
      try emit(
        "<li><a href=\"#t\(i)\">\(escape(object.name))</a> <small>· \(object.columns.count)</small></li>"
      )
    }
    try emit("</ol></nav>")
    let back = escape(L("schema.back"))
    for (i, object) in objects.enumerated() {
      let type = escape(L(object.view ? "ui.view" : "schema.tables"))
      try emit(
        "<section id=\"t\(i)\"><div class=\"head\"><h2><b>\(type)</b>\(escape(object.name))</h2><a href=\"#top\">↑ \(back)</a></div>"
      )
      try table(
        "structure.cols",
        [
          "schema.position", "structure.column", "ui.type", "structure.null", "structure.key",
          "structure.default", "structure.extra", "structure.collation", "structure.comment",
        ], object.columns)
      try table(
        "ui.indexes",
        [
          "ui.index_name", "schema.position", "structure.column", "design.unique", "ui.type",
          "index.prefix", "schema.order", "structure.comment",
        ], object.indexes)
      try table(
        "ui.relations",
        [
          "schema.foreignName", "schema.position", "structure.column", "ui.database",
          "ui.parent_table", "ui.parent_column", "ON UPDATE", "ON DELETE",
        ], object.references)
      try emit("</section>\n")
    }
    try emit("</main></body></html>")
    if !buffer.isEmpty { try write(buffer) }
  }
}
