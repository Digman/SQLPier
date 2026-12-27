import AppKit

/// The export is assembled from an explicit list of fields. Never pass through a
/// profile, result rows, raw query diagnostics, DDL or statement history.
struct AIContext {
  enum Part: String, CaseIterable {
    case sql, dialect, columns, indexes, references, metrics, plan, error, database
    var title: String {
      switch self {
      case .sql: return L("ai.part.sql")
      case .dialect: return L("ai.part.dialect")
      case .columns: return L("ai.part.columns")
      case .indexes: return L("ai.part.indexes")
      case .references: return L("ai.part.references")
      case .metrics: return L("ai.part.metrics")
      case .plan: return L("ai.part.plan")
      case .error: return L("ai.part.error")
      case .database: return L("ai.part.database")
      }
    }
  }

  /// Driver diagnostics can quote SQL, row values and local paths. Retain only
  /// a numeric server code or a known SQLite category, never the message.
  struct Issue: Equatable {
    let summary: String
    init?(_ message: String, lite: Bool) {
      if lite {
        let categories = ["no such table", "no such column", "no such function",
          "ambiguous column name", "UNIQUE constraint failed", "NOT NULL constraint failed",
          "CHECK constraint failed", "FOREIGN KEY constraint failed", "database is locked",
          "datatype mismatch", "incomplete input"]
        if let category = categories.first(where: { message == $0 || message.hasPrefix($0 + ":") }) {
          summary = category
        } else if message.hasPrefix("near "), message.contains(": syntax error") {
          summary = "syntax error"
        } else { return nil }
      } else {
        guard let prefix = ["MySqlError { ERROR ", "ERROR "].first(where: { message.hasPrefix($0) })
        else { return nil }
        let number = message.dropFirst(prefix.count)
        guard let end = number.firstIndex(of: " "), number[end...].hasPrefix(" ("),
          let code = UInt16(number[..<end]) else { return nil }
        summary = "ERROR \(code)"
      }
    }
  }

  static func masked(_ sql: String, lite: Bool, selection: NSRange? = nil) -> String? {
    let text = sql as NSString
    func render(_ escapes: Bool) -> String? {
      let range: NSRange
      if let selection {
        let script = SQLScript(sql, lite: lite, backslashEscapes: escapes)
        guard let active = script.range(selection, scope: .automatic) else { return nil }
        range = active
      } else {
        range = NSRange(location: 0, length: text.length)
      }
      // Start at the beginning of the document. A selection can start inside a secret or a comment.
      var result = "", cursor = range.location
      let end = NSMaxRange(range)
      let mode = SQLLex.scan(text, in: NSRange(location: 0, length: end),
        lite: lite, backslashEscapes: escapes, lineCommentsToLF: true) { kind, token in
        guard NSMaxRange(token) > range.location else { return }
        let replacement: String
        switch kind {
        case .comment: replacement = " "
        case .string, .number: replacement = "?"
        case .identifier where text.character(at: token.location) == 34: replacement = "?"
        default: return
        }
        if token.location > cursor {
          result += text.substring(with: NSRange(location: cursor, length: token.location - cursor))
        }
        result += replacement
        cursor = NSMaxRange(token)
      }
      if cursor < end { result += text.substring(with: NSRange(location: cursor, length: end - cursor)) }
      if case .string(let delimiter) = mode, delimiter == 96 || delimiter == 93 { return nil }
      let output = result.trimmingCharacters(in: .whitespacesAndNewlines)
      return output.isEmpty ? nil : output
    }
    guard let masked = render(true) else { return nil }
    if !lite && sql.utf8.contains(92) {
      guard let alternative = render(false), masked.utf8.elementsEqual(alternative.utf8) else { return nil }
    }
    return masked
  }

  private static func project(_ data: Object, including allowed: (String) -> Bool) -> Object? {
    let columns = data.columns
    let keep = columns.indices.filter { allowed(columns[$0].lowercased()) }
    guard !keep.isEmpty else { return nil }
    let rows = data.rows.filter { $0.count == columns.count }.map { row in keep.map { row[$0] } }
    return ["columns": keep.map { columns[$0] }, "rows": rows]
  }

  static func schema(_ shape: TableShape, sections: [Int: Object]) -> Object {
    var result: Object = ["table": shape.table, "database": shape.database, "view": shape.view]
    if let columns = sections[0] {
      let offset = !shape.lite && columns.columns.count == 9 ? 1 : 0
      result["columns"] = columns.rows.compactMap { row -> Object? in
        guard row.count >= 4 + offset, let name = row[0] as? String, let type = row[1] as? String else { return nil }
        // ENUM/SET members can contain business values.
        let kind = type.split(separator: "(", maxSplits: 1).first?.lowercased() ?? ""
        let key = cellText(row[3 + offset])
        let flag = cellText(row[2 + offset])
        var field: Object = ["name": name, "type": ["enum", "set"].contains(kind) ? kind : type, "key": key]
        // SQLite completion caches raw notnull. A zero flag alone cannot
        // distinguish an INTEGER PRIMARY KEY rowid alias from a nullable key.
        if shape.lite && flag == "0" {
          if key != "PRI" || kind != "integer" { field["nullable"] = "YES" }
        } else {
          field["nullable"] = shape.lite && flag == "1" ? "NO" : flag
        }
        return field
      }
    }
    for (index, key, allowed) in [
      (1, "indexes", ["key_name", "non_unique", "seq_in_index", "column_name", "collation",
        "sub_part", "index_type", "name", "unique", "seqno", "origin", "partial"]),
      (2, "references", ["constraint_name", "column_name", "referenced_table_schema",
        "referenced_table_name", "referenced_column_name", "ordinal_position", "update_rule",
        "delete_rule", "table", "from", "to", "id", "seq", "on_update", "on_delete"]),
    ] {
      guard let data = sections[index] else { continue }
      result[key] = project(data, including: allowed.contains)
    }
    return result
  }

  private static func metrics(_ report: QueryReport) -> Object {
    var result: Object = ["rows": report.rows, "sets": report.sets, "truncated": report.truncated,
      "serverMs": report.serviceMS, "totalMs": report.totalMS]
    if let analysis = report.analysis {
      result["readMicros"] = analysis.readMicros
      result["firstMicros"] = analysis.firstMicros
      result["counters"] = analysis.counters
      result["statement"] = analysis.statement
      if let plan = analysis.plan {
        let allowed = ["id", "select_type", "table", "type", "key", "rows", "filtered", "parent"]
        let keys = plan.columns.indices.filter { allowed.contains(plan.columns[$0].lowercased()) }
        let detail = plan.columns.firstIndex { $0.lowercased() == "detail" }
        result["planClipped"] = plan.clipped
        result["plan"] = plan.rows.map { row -> Object in
          var record = Object()
          for i in keys { record[plan.columns[i]] = row[i] }
          if let detail, let text = row[detail] {
            record["steps"] = ["SCAN", "SEARCH", "COVERING INDEX", "TEMP B-TREE", "LEFT-JOIN"]
              .filter { text.contains($0) }
          }
          return record
        }
      }
    }
    return result
  }

  private let database: String
  private let engine: String
  private let version: String?
  private let query: String?
  private let tables: [Object]
  private let execution: Object?
  private let issue: Issue?

  init(dialect: SQLDialect, database: String = "", query: String? = nil,
       tables: [Object] = [], report: QueryReport? = nil, issue: Issue? = nil) {
    self.database = database
    self.query = query
    self.tables = tables
    self.issue = issue
    execution = report.map(Self.metrics)
    switch dialect.engine {
    case .sqlite: engine = "SQLite"
    case .maria: engine = "MariaDB"
    case .mysql: engine = "MySQL"
    }
    version = dialect.version.map { "\($0 / 10000).\($0 / 100 % 100).\($0 % 100)" }
  }

  var available: [Part] {
    Part.allCases.filter { part in
      switch part {
      case .sql: return query != nil
      case .dialect: return true
      case .columns, .indexes, .references: return tables.contains { $0[part.rawValue] != nil }
      case .metrics: return execution != nil
      case .plan: return execution?["plan"] != nil
      case .error: return issue != nil
      case .database: return !database.isEmpty || tables.contains { !$0.str("database").isEmpty }
      }
    }
  }

  var defaults: Set<Part> { Set(available).subtracting([.database]) }

  private func schema(_ parts: Set<Part>) -> [Object] {
    tables.compactMap { source in
      var table = Object()
      for part in [Part.columns, .indexes, .references] where parts.contains(part) {
        table[part.rawValue] = source[part.rawValue]
      }
      guard !table.isEmpty else { return nil }
      table["table"] = source["table"]
      table["view"] = source["view"]
      if parts.contains(.database) {
        table["database"] = source["database"]
      } else if let refs = table["references"] as? Object {
        table["references"] = Self.project(refs) { $0 != "referenced_table_schema" }
      }
      return table
    }
  }

  func text(_ parts: Set<Part>) -> String? {
    var data = Object()
    if parts.contains(.dialect) {
      data["dialect"] = engine
      data["version"] = version
    }
    if parts.contains(.database), !database.isEmpty { data["database"] = database }
    if parts.contains(.sql) { data["sql"] = query }
    if parts.contains(.error) { data["error"] = issue?.summary }
    let schema = schema(parts)
    if !schema.isEmpty { data["schema"] = schema }
    if let execution {
      let fields = execution.filter { key, _ in
        parts.contains(key == "plan" || key == "planClipped" ? .plan : .metrics)
      }
      if !fields.isEmpty { data["execution"] = fields }
    }
    guard !data.isEmpty else { return nil }
    guard let bytes = try? JSONSerialization.data(withJSONObject: data,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
    let task = L(data["error"] != nil ? "ai.errorTask" : data["execution"] != nil ? "ai.planTask"
      : data["sql"] != nil ? "ai.queryTask" : "ai.schemaTask")
    return task + "\n" + L("ai.safety") + "\n\n" + String(decoding: bytes, as: UTF8.self)
  }

  func preview(to board: NSPasteboard = .general, valid: () -> Bool) {
    guard let reviewed = AIReview(context: self).run(), valid() else { return }
    QueryPane.publishText(reviewed, to: board)
  }
}

extension QueryPane {
  /// Only reuse the current schema cache. A context preview never starts a database request.
  func relatedSchema(_ query: String, in ws: Workspace) -> [Object] {
    let store = SchemaStore.shared
    guard store.canReuse(in: ws, tab: self), SQL.sameName(dbName, ws.database) else { return [] }
    let text = query as NSString
    var index = SQLTextIndex()
    index.reset(text, lite: profile.lite, indexLines: false)
    guard let parsed = SQLCompletion(text, caret: 0, index: &index, vocabulary: editor.vocabulary) else { return [] }
    var seen = Set<SchemaStore.Key>()
    var tables = [Object]()
    for binding in parsed.sources where binding.localColumns == nil {
      let database = binding.database ?? dbName
      let known = SQL.sameName(database, dbName) ? ws.directory?.service.knownKind(binding.table) : nil
      let kinds = known.map { [$0 == "view"] } ?? [false, true]
      for view in kinds {
        let shape = TableShape(database: database, table: binding.table, lite: profile.lite, view: view)
        let key = ws.schemaKey(shape, tab: self)
        guard seen.insert(key).inserted else { break }
        var sections = [Int: Object]()
        sections[0] = store.cached(key, .fields) ?? store.cached(key, .columns)
        sections[1] = store.cached(key, .indexes) ?? store.cached(key, .indexDetails)
        sections[2] = store.cached(key, .keys) ?? store.cached(key, .references)
        if sections.isEmpty { continue }
        tables.append(AIContext.schema(shape, sections: sections))
        break
      }
    }
    return tables
  }

  /// Compare the actual execution text, not masked SQL. Different values can
  /// have different query plans, even if both previews contain the same '?'.
  private func matchesExecution(_ selection: NSRange) -> Bool {
    guard let source = reportSource, source.job == job, !job.isEmpty,
      SQL.sameName(source.database, dbName), !running, !pendingStart, !pageLoading,
      !closedSession, !statusUnknown, !missingReceipt, !submissionRefused, disconnect == nil,
      completedReport || (failed && queryIssue != nil),
      let current = try? SQLScript(editor.string, lite: profile.lite).executable(selection) else { return false }
    return source.sql.utf8.elementsEqual(current.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
      && source.sql.utf8.elementsEqual(lastSQL.utf8)
  }

  func copyAIContext(report: Bool = false, to board: NSPasteboard = .general) {
    guard let ws = workspace, ws.current === self, !report || completedReport else { return }
    let source = EditorCatalog.Scope(ws, self), generation = editRevision
    let selected = editor.selectedRange(), originalJob = job, request = requestNumber
    guard let sql = AIContext.masked(report ? lastSQL : editor.string, lite: profile.lite,
      selection: report ? nil : selected) else { notice(L("ai.copy"), L("ai.cannotMask")); return }
    let matches = report || matchesExecution(selected)
    let database = report ? reportSource?.database ?? "" : dbName
    let tables = SQL.sameName(database, dbName) ? relatedSchema(sql, in: ws) : []
    let content = AIContext(dialect: editor.vocabulary.dialect, database: database, query: sql,
      tables: tables, report: matches && completedReport ? queryReport : nil,
      issue: matches && failed ? queryIssue : nil)
    content.preview(to: board) {
      guard ws.current === self, ws.owner?.active === ws, EditorCatalog.Scope(ws, self) == source
      else { return false }
      if matches && (requestNumber != request || job != originalJob || statusUnknown || missingReceipt) {
        return false
      }
      return report ? completedReport : generation == editRevision && editor.selectedRange() == selected
    }
  }
}
