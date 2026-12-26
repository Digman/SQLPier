import AppKit

/// 仅在 ON 后手动请求。按一对实体表读取完整外键，列名相似不构成关联依据。
struct SQLJoin {
  let left: SQLBinding
  let right: SQLBinding

  init?(sources: [SQLBinding]) {
    guard sources.count == 2, sources.allSatisfy({ $0.localColumns == nil && !$0.table.isEmpty }),
      sources[0].reference.caseInsensitiveCompare(sources[1].reference) != .orderedSame,
      sources[0].table.caseInsensitiveCompare(sources[1].table) != .orderedSame else { return nil }
    left = sources[0]
    right = sources[1]
  }

  func query(database: String, lite: Bool) -> String? {
    guard !database.isEmpty, [left, right].allSatisfy({ source in
      SQL.sameName(source.database ?? database, database) && !source.table.utf8.contains(0)
        && source.table.utf8.count <= 512
    }) else { return nil }
    let a = SQL.literal(left.table, lite: lite), b = SQL.literal(right.table, lite: lite)
    if lite {
      return """
        SELECT \(a),id,seq+1,`from`,`table`,`to` FROM pragma_foreign_key_list(\(a)) WHERE `table`=\(b)
        UNION ALL
        SELECT \(b),id,seq+1,`from`,`table`,`to` FROM pragma_foreign_key_list(\(b)) WHERE `table`=\(a)
        ORDER BY 1,2,3 LIMIT 257
        """
    }
    let db = SQL.literal(database, lite: false)
    return """
      SELECT TABLE_NAME,CONSTRAINT_NAME,ORDINAL_POSITION,COLUMN_NAME,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME
      FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=\(db) AND REFERENCED_TABLE_SCHEMA=\(db)
      AND ((TABLE_NAME=\(a) AND REFERENCED_TABLE_NAME=\(b)) OR (TABLE_NAME=\(b) AND REFERENCED_TABLE_NAME=\(a)))
      ORDER BY TABLE_NAME,CONSTRAINT_NAME,ORDINAL_POSITION LIMIT 257
      """
  }

  func conditions(_ rows: Cells) -> [SQLCandidate] {
    guard rows.count <= 256 else { return [] }
    var groups = [Data: [String]]()
    for row in rows {
      guard row.count == 6, let source = row[0] as? String, let constraint = row[1] as? String,
        let ordinal = row[2] as? String, let field = row[3] as? String,
        let target = row[4] as? String, let key = row[5] as? String,
        ![field, key, constraint].contains(where: { $0.isEmpty || $0.utf8.contains(0) }) else { return [] }
      let forward = SQL.sameName(source, left.table)
      guard SQL.sameName(source, forward ? left.table : right.table),
        SQL.sameName(target, forward ? right.table : left.table) else { return [] }
      let id = Data((source + "\u{0}" + constraint).utf8)
      guard Int(ordinal) == groups[id, default: []].count + 1 else { return [] }
      let lhs = SQL.qualified(left.reference, forward ? field : key)
      let rhs = SQL.qualified(right.reference, forward ? key : field)
      groups[id, default: []].append(lhs + " = " + rhs)
    }
    return groups.values.map { SQLCandidate($0.joined(separator: " AND "), .condition) }
  }
}

/// One editor owns one catalog cache. Refresh, reconnect, or switching databases
/// discards the whole cache, including callbacks waiting for old lookups.
final class EditorCatalog {
  struct Scope: Equatable {
    let session: String
    let connection: String
    let revision: Int
    let database: Data
    let documentDatabase: Data
    let refresh: Int, schemaRevision: Int
    let directory: ObjectIdentifier?
    init(_ ws: Workspace, _ tab: QueryPane) {
      session = tab.session
      connection = ws.profile.str("id")
      revision = ws.profile.num("revision")
      database = Data(ws.database.utf8)
      documentDatabase = Data(tab.dbName.utf8)
      refresh = ws.refreshID
      schemaRevision = ws.schemaRevision
      directory = ws.directory.map { ObjectIdentifier($0) }
    }
  }
  private enum Key: Hashable {
    case fields(Data, Data)
    case objects(Data, Data)
    case join([Data])
  }
  private var scope: Scope?
  private var refreshed = ProcessInfo.processInfo.systemUptime
  private var generation = 0
  private var cache = [Key: [SQLCandidate]]()
  private var waiting = [Key: ([SQLCandidate]) -> Void]()

  private func request(
    _ key: Key, sql: String, ws: Workspace, tab: QueryPane,
    decode: @escaping (Cells) -> [SQLCandidate], done: @escaping ([SQLCandidate]) -> Void
  ) {
    let reusable = SchemaStore.shared.canReuse(in: ws, tab: tab)
    if reusable, let hit = cache[key] { done(hit); return }
    if reusable && waiting.updateValue(done, forKey: key) != nil { return }
    let ticket = generation
    let apply: SchemaStore.Reply = { [weak self, weak ws, weak tab] response in
      guard let self, ticket == self.generation,
        let deliver = reusable ? self.waiting.removeValue(forKey: key) : done, let ws, let tab,
        self.scope == Scope(ws, tab), ws.current === tab, !tab.closedSession, !tab.sessionLost,
        let data = try? response.get() as? Object, !data.flag("truncated"), data.str("error").isEmpty,
        let rows = data["rows"] as? Cells
      else { return }
      let entries = decode(rows)
      if reusable && SchemaStore.shared.canReuse(in: ws, tab: tab) {
        if self.cache.count >= 16 { self.cache.removeAll(keepingCapacity: true) }
        self.cache[key] = entries
      }
      deliver(entries)
    }
    if case .fields(let database, let name) = key {
      let shape = TableShape(database: String(decoding: database, as: UTF8.self),
        table: String(decoding: name, as: UTF8.self), lite: ws.profile.lite, view: false)
      ws.readPart(.columns, shape: shape, sql: sql, lowPriority: true, valid: { [weak self, weak tab, weak ws] in
        self?.generation == ticket && tab != nil && ws?.current === tab
      }, apply)
    } else { ws.readSchema(sql, apply) }
  }

  static func allows(_ database: String, ws: Workspace) -> Bool {
    !database.isEmpty && (SQL.sameName(ws.database, database)
      || (!ws.profile.lite && ws.databaseNames.contains { SQL.sameName($0, database) }))
  }

  private func fields(
    _ binding: SQLBinding, ws: Workspace, tab: QueryPane,
    done: @escaping ([SQLCandidate]) -> Void
  ) {
    let database = binding.database ?? ws.database
    let name = binding.table
    guard binding.localColumns == nil, Self.allows(database, ws: ws), !name.isEmpty,
      !name.utf8.contains(0), name.utf8.count <= 512 else { return }
    let sql = TableShape(database: database, table: name, lite: ws.profile.lite, view: false).editFieldsSQL
    request(.fields(Data(database.utf8), Data(name.utf8)), sql: sql, ws: ws, tab: tab, decode: { rows in
      rows.compactMap { row in
        guard row.count >= 2, let name = row[0] as? String, !name.isEmpty else { return nil }
        let primary = row.count > 3 && cellText(row[3]) == "PRI"
        return SQLCandidate(name, primary ? .key : .column, detail: cellText(row[1]))
      }
    }, done: done)
  }

  /// The read-only channel accepts literal patterns. Escape SQL wildcards so
  /// a common table prefix such as "log_" does not also match "login".
  static func objectQuery(database: String, prefix: String) -> String {
    let pattern = prefix.replacingOccurrences(of: "!", with: "!!", options: .literal)
      .replacingOccurrences(of: "%", with: "!%", options: .literal)
      .replacingOccurrences(of: "_", with: "!_", options: .literal) + "%"
    return """
      SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES
      WHERE TABLE_SCHEMA = \(SQL.literal(database, lite: false))
      AND TABLE_NAME LIKE \(SQL.literal(pattern, lite: false)) ESCAPE '!'
      ORDER BY TABLE_NAME LIMIT 100
      """
  }

  private func objects(
    _ database: String, prefix: String, ws: Workspace, tab: QueryPane,
    done: @escaping ([SQLCandidate]) -> Void
  ) {
    guard Self.allows(database, ws: ws) else { return }
    if SQL.sameName(ws.database, database) {
      if let directory = ws.directory?.service {
        directory.complete(prefix) { [weak directory] matches in
          guard let directory else { return }
          done(matches.map { SQLCandidate($0, directory.knownKind($0) == "view" ? .view : .table) })
        }
      } else {
        let lookup = prefix.lowercased()
        var found = [SQLCandidate]()
        for node in ws.nodes.prefix(2).flatMap(\.children) where node.searchTitle.hasPrefix(lookup) {
          found.append(SQLCandidate(node.title, node.listedAsView ? .view : .table))
          if found.count == 100 { break }
        }
        done(found)
      }
    } else {
      // A qualified name in a second visible database must not replace the
      // user's sidebar selection or fetch an unbounded list from the server.
      let sql = Self.objectQuery(database: database, prefix: prefix)
      request(.objects(Data(database.utf8), Data(prefix.utf8)), sql: sql, ws: ws, tab: tab, decode: { rows in
        rows.compactMap { row in
          guard row.count >= 2, let name = row[0] as? String, !name.isEmpty else { return nil }
          return SQLCandidate(name, cellText(row[1]).lowercased().contains("view") ? .view : .table)
        }
      }, done: done)
    }
  }

  func lookup(
    _ context: SQLCompletion, tab: QueryPane, options: EditorOptions, manual: Bool,
    done: @escaping ([SQLCandidate]) -> Void
  ) {
    guard let ws = tab.workspace, ws.current === tab,
      SQL.sameName(tab.dbName, ws.database), !tab.sessionLost, !tab.closedSession,
      ws.loadMode != "Manual" || ws.directory != nil || !ws.nodes.isEmpty
    else { return }
    let current = Scope(ws, tab)
    let now = ProcessInfo.processInfo.systemUptime
    if scope != current || now - refreshed >= SchemaStore.lifetime || !SchemaStore.shared.canReuse(in: ws, tab: tab) {
      refreshed = now
      generation &+= 1
      scope = current
      cache.removeAll()
      waiting.removeAll()
    }
    if let last = context.path.last {
      if context.place == .object {
        if context.path.count == 1 { objects(last, prefix: context.prefix, ws: ws, tab: tab, done: done) }
      } else if context.path.count == 2 {
        fields(SQLBinding(database: context.path[0], table: last, alias: nil), ws: ws, tab: tab, done: done)
      } else if let source = context.binding(for: last) {
        if options.alias || SQL.sameName(source.table, last) {
          fields(source, ws: ws, tab: tab) { fields in
            done(fields.map { context.field($0, from: source, options: options) })
          }
        }
      } else if Self.allows(last, ws: ws) {
        objects(last, prefix: context.prefix, ws: ws, tab: tab, done: done)
      } else {
        fields(SQLBinding(database: nil, table: last, alias: nil), ws: ws, tab: tab, done: done)
      }
      return
    }
    if context.place == .object || (manual && context.sources.isEmpty) {
      objects(ws.database, prefix: context.prefix, ws: ws, tab: tab, done: done)
    }
    guard context.place == .expression, options.context else { return }
    if manual, context.prefix.isEmpty, let join = context.join,
      options.alias || (join.left.alias == nil && join.right.alias == nil),
      let sql = join.query(database: ws.database, lite: ws.profile.lite) {
      let names = [join.left.table, join.right.table, join.left.reference, join.right.reference]
      request(.join(names.map { Data($0.utf8) }), sql: sql, ws: ws, tab: tab,
        decode: join.conditions, done: done)
    }
    // 普通输入只用已有缓存。手动补全每次最多补读四个来源；同表自连接只取一次。
    var groups = [[SQLBinding]]()
    for source in context.sources.prefix(4) where source.localColumns == nil {
      let db = source.database ?? ws.database
      guard Self.allows(db, ws: ws) else { continue }
      if let i = groups.firstIndex(where: {
        SQL.sameName($0[0].database ?? ws.database, db) && SQL.sameName($0[0].table, source.table)
      }) { groups[i].append(source) } else { groups.append([source]) }
    }
    for group in groups {
      let source = group[0]
      let receive: ([SQLCandidate]) -> Void = { fields in
        done(group.flatMap { table in fields.map { context.field($0, from: table, options: options) } })
      }
      if manual {
        fields(source, ws: ws, tab: tab, done: receive)
      } else {
        let database = source.database ?? ws.database
        if let names = cache[.fields(Data(database.utf8), Data(source.table.utf8))] { receive(names) }
      }
    }
  }
}
