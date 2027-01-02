import AppKit

/// Captured at presentation, not at the end of a metadata lookup or alert.
struct TableTarget {
  weak var workspace: Workspace?
  weak var tab: QueryPane?
  let database: String
  private let id: String
  private let revision: Int
  private let valid: () -> Bool

  init(_ ws: Workspace, valid: @escaping () -> Bool = { true }) {
    workspace = ws
    tab = ws.current
    database = ws.database
    id = ws.profile.str("id")
    revision = ws.profile.num("revision")
    self.valid = valid
  }

  var matches: Bool {
    guard let ws = workspace, let tab, tab.workspace === ws, ws.owner?.active === ws, ws.current === tab,
      ws.profile.num("revision") == revision, SQL.sameName(ws.profile.str("id"), id),
      SQL.sameName(ws.database, database), SQL.sameName(tab.dbName, database)
    else { return false }
    return !ws.profile.flag("readonly") && !tab.closedSession && !tab.sessionLost && valid()
  }

  func submit(
    _ change: TableChange, panel: ToolPanel? = nil,
    completed: @escaping () -> Void = {},
    rejected: @escaping (String) -> Void = { notice($0) }
  ) {
    guard matches, let ws = workspace, SQL.sameName(database, change.shape.database),
      change.shape.lite == ws.profile.lite,
      panel == nil || panel?.canSubmit(in: ws) == true
    else {
      rejected(L("structure.changed"))
      return
    }
    if let action = change.confirmation, let item = change.removes {
      let message = [ws.profile.str("name"), item, change.sql, L("tableChange.permanent")].joined(
        separator: "\n")
      guard
        CompactAlert(
          L(change.action == .empty ? "tableChange.emptyTitle" : "tableChange.dropTitle"),
          message, confirm: action, destructive: true
        ).run()
      else { return }
    }
    if let name = change.sqliteIndex {
      let sql =
        "SELECT tbl_name FROM main.sqlite_schema WHERE type='index' AND name="
        + SQL.literal(name, lite: true)
      panel?.setSubmitting(L("structure.recheck"))
      ws.readSchema(sql) { [weak panel] response in
        panel?.setSubmitting(nil)
        guard let panel, panel.presented, self.matches,
          let data = try? response.get() as? Object, !data.flag("truncated"), data.rows.count == 1,
          SQL.sameName(data.rows.first?.first as? String, change.shape.table)
        else {
          rejected(L("structure.recheckFailed"))
          return
        }
        self.execute(change, panel: panel, completed: completed, rejected: rejected)
      }
      return
    }
    execute(change, panel: panel, completed: completed, rejected: rejected)
  }

  private func execute(
    _ change: TableChange, panel: ToolPanel?,
    completed: @escaping () -> Void, rejected: @escaping (String) -> Void
  ) {
    guard let ws = workspace, let tab, matches, ws.window?.attachedSheet == nil,
      panel?.attachedSheet == nil, panel == nil || panel?.canSubmit(in: ws) == true,
      !tab.running, !tab.pendingStart, !tab.statusUnknown, !tab.missingReceipt,
      tab.gridEditing.borrowed == nil, tab.rowCheck == nil, !tab.gridEditing.pending,
      tab.sampleReads.isEmpty,
      ws.tableWrite == nil, id != "demo" || !tab.closeRisk.mayRollback
    else {
      rejected(L("tableChange.busy"))
      return
    }
    let example = id == "demo" ? (tab.session, tab.lease) : nil
    #if SQLPIER_UI_TESTS
      let send = ws.schemaSender
    #else
      let send: StartDelivery.Sender? = nil
    #endif
    guard
      let operation = SchemaExecution(
        profile: ws.profile, change: change, example: example, send: send,
        report: { [weak ws, weak tab, weak panel] result in
          guard let ws, let tab, let operation = ws.tableWrite else { return }
          if case .missing = result {
            ws.invalidateInfo(from: tab)
            DispatchQueue.main.async { [weak ws, weak tab, weak operation, weak panel] in
              guard let ws, let tab, let operation, ws.tableWrite === operation else { return }
              if alert(
                L("tableChange.unknown"), change.sql, confirm: L("query.readStatus"))
              {
                operation.check()
              } else {
                // 放弃交互回读后，原清理流程仍会等候任务结束。期间新读的字段也可能过期。
                let finish = operation.onClose
                let cleaned = SchemaStore.shared.beginCleanup(ws, tab: tab)
                operation.onClose = { released in
                  cleaned(released)
                  finish?(released)
                }
                operation.dismiss()
                ws.tableWrite = nil
                if id == "demo" { tab.interruptSample() }
                panel?.showReceipt(L("tableChange.unknown"), sql: change.sql)
                ws.updateCatalogStatus(L("tableChange.unknown"), failure: true)
                ws.updateRun()
              }
            }
            return
          }
          ws.tableWrite = nil
          panel?.setSubmitting(nil)
          ws.updateRun()
          switch result {
          case .applied:
            if id == "demo" { tab.sampleChanged = true }
            ws.tableChanged(change, from: tab, reveal: matches, completed: completed)
          case .rejected(let error):
            ws.updateCatalogStatus(error, failure: true)
            rejected(error)
          case .indeterminate(let detail):
            ws.invalidateInfo(from: tab)
            if id == "demo" { tab.interruptSample() }
            ws.updateCatalogStatus(L("tableChange.unknown"), failure: true)
            let message = [L("tableChange.unknown"), detail].filter { !$0.isEmpty }.joined(
              separator: "\n")
            if let panel {
              panel.showReceipt(message, sql: change.sql)
            } else {
              showText(L("ui.outcome_unknown_verify_state"), message + "\n\n" + change.sql)
            }
          case .missing: break
          }
        })
    else {
      rejected(L("structure.changed"))
      return
    }
    operation.onSampleLease = { [weak tab] in tab?.lease = $0 }
    operation.trackCleanup(in: ws, tab: tab)
    ws.tableWrite = operation
    panel?.setSubmitting(L("tableChange.running"))
    ws.updateCatalogStatus(L("tableChange.running"))
    ws.updateRun()
    do { try operation.apply() } catch {
      ws.tableWrite = nil
      panel?.setSubmitting(nil)
      ws.updateRun()
      ws.updateCatalogStatus(error.localizedDescription, failure: true)
      rejected(error.localizedDescription)
    }
  }
}

extension Workspace {
  func readColumnNames(_ table: String, from source: TableTarget,
    done: @escaping (Result<[String], Error>) -> Void) {
    readSchema(columnSQL(table), from: source) { result in
      done(Result {
        guard let reply = try result.get() as? Object, !reply.flag("truncated"), reply.str("error").isEmpty,
          !reply.rows.isEmpty else { throw PierError(L("structure.fail")) }
        return try reply.rows.map { row in
          guard let name = row.first as? String, !name.isEmpty else { throw PierError(L("structure.fail")) }
          return name
        }
      })
    }
  }

  /// The tree was populated by a column read, not by a structure inspector.
  /// Compare the same unmodified rows immediately before offering the destructive action.
  func checkColumn(_ node: Node, in shape: TableShape, valid: @escaping () -> Bool,
    done: @escaping (Result<(target: TableTarget, change: TableChange), Error>) -> Void) {
    guard !node.loading, node.kind == "column",
      let group = tree.parent(forItem: node) as? Node, let baseline = group.columnRows,
      let table = tree.parent(forItem: group) as? Node, table.kind == "table", table.loaded,
      table.children.contains(group),
      SQL.sameName(table.title, shape.table), SQL.sameName(self.shape?.target, shape.target)
    else { return }
    let version = table.detailVersion
    // Modal confirmation still processes pending DDL receipts. Check this
    // exact node again in execute(), after the user accepts the alert.
    let target = TableTarget(self) { [weak self, weak table, weak group] in
      guard let self, let table, let group, valid(), table.detailVersion == version else { return false }
      return self.tree.parent(forItem: node) as? Node === group && table.children.contains(group)
        && SQL.sameName(self.shape?.target, shape.target)
    }
    guard target.matches else { return }
    node.loading = true
    readSchema(columnSQL(shape.table), from: target) { result in
      node.loading = false
      guard target.matches else { return }
      done(Result {
        guard let data = try result.get() as? Object, data.str("error").isEmpty, !data.flag("truncated"),
          !baseline.isEmpty, SchemaStore.sameRows(baseline, data.rows)
        else { throw PierError(L("structure.recheckFailed")) }
        return (target, try .remove(shape, .column, name: node.title))
      })
    }
  }

  /// Streaming inspectors and exports own one metadata job, never the source
  /// connection. Retain the busy flag until the borrowed result is released.
  func schemaReader(_ sql: String, database: String, from tab: QueryPane) throws -> CatalogReader {
    guard tab.workspace === self, tabs.contains(where: { $0 === tab }), !tab.closedSession,
      !tab.sessionLost, SQL.sameName(tab.dbName, database),
      tab.profile.num("revision") == profile.num("revision") else {
      throw PierError(L("structure.changed"))
    }
    guard profile.str("id") == "demo", tab.sampleChanged else {
      return readerForCatalog(sql: sql, database: database)
    }
    guard tab.canReadSample, tab.sampleReads.isEmpty else {
      throw PierError(L("tableChange.busy"))
    }
    let reader = CatalogReader(
      profile: tab.profile, database: database, sql: sql, borrowing: (tab.session, tab.lease))
    tab.gridEditing.borrowed = reader
    reader.onFinish = { [weak tab, weak reader] _ in
      guard let tab, let reader, tab.gridEditing.borrowed === reader else { return }
      tab.gridEditing.borrowed = nil
      tab.workspace?.updateRun()
    }
    updateRun()
    return reader
  }

  /// Metadata normally uses the service's read-only query path. The example is
  /// an in-memory database per tab. After a schema change, serialize its reads
  /// on that same lease and release only the individual metadata jobs.
  func readSchema(
    _ sql: String, from source: TableTarget? = nil,
    _ done: @escaping (Result<Any, Error>) -> Void
  ) {
    let tab: QueryPane?
    if let source {
      guard source.workspace === self, let origin = source.tab,
        tabs.contains(where: { $0 === origin }), SQL.sameName(source.database, origin.dbName),
        !origin.closedSession, !origin.sessionLost
      else {
        done(.failure(PierError(L("structure.changed"))))
        return
      }
      tab = origin
    } else {
      tab = current
    }
    let request: Object = [
      "op": "query", "id": profile.executionID, "revision": profile.num("revision"), "sql": sql,
    ]
    #if SQLPIER_UI_TESTS
      if let schemaSender {
        schemaSender(request, done)
        return
      }
    #endif
    guard let tab, tab.sampleChanged, profile.str("id") == "demo" else {
      RPC.send(request, done)
      return
    }
    tab.sampleReads.append((sql, done))
    if tab.sampleReads.count == 1 {
      nextSampleRead(tab)
      updateRun()
    }
  }

  private func nextSampleRead(_ tab: QueryPane) {
    guard let (sql, done) = tab.sampleReads.first else { return }
    guard tab.canReadSample else {
      let requests = tab.sampleReads
      tab.sampleReads.removeAll()
      requests.forEach { $0.1(.failure(PierError(L("tableChange.busy")))) }
      return
    }
    let reader = CatalogReader(
      profile: tab.profile, database: tab.dbName, sql: sql,
      borrowing: (tab.session, tab.lease))
    var rows = Cells()
    reader.start { [weak self, weak tab] batch, finished, error in
      rows += batch
      guard finished, let self, let tab else { return }
      tab.sampleReads.removeFirst()
      if !tab.sampleReads.isEmpty { self.nextSampleRead(tab) }
      if let error {
        done(.failure(error))
      } else {
        done(.success(["columns": reader.headers, "rows": rows] as Object))
      }
      self.updateRun()
    }
  }

  /// Only confirmed designer writes have a known footprint. Expire old reads
  /// before the inspector reloads, including those held by other windows.
  func tableChanged(_ change: TableChange, from source: QueryPane, reveal: Bool, completed: () -> Void = {}) {
    let store = SchemaStore.shared, id = source.profile.executionID
    let destination = change.destinationShape, targets = change.affectedShapes
    let shape = change.action == .copy ? destination : change.shape
    for item in targets {
      store.invalidate(id, session: id == "demo" ? source.session : nil, shape: item, revision: source.profile.num("revision"))
    }
    var expanded = [(Workspace, Node)]()
    for ws in id == "demo" ? [self] : store.matching(source.profile) {
      ws.schemaRevision &+= 1
      for item in targets {
        ws.expireSchemaViews(shape: item, source: source, afterAlter: change.alteration)
      }
      if id == "demo" {
        guard ws.current === source else { continue }
        ws.sampleCatalogSession = source.session
      }
      if SQL.sameName(ws.database, shape.database) {
        if change.action == .rename {
          ws.columnOptions.rename(shape.table, to: destination.table)
        } else if change.alteration == .columns || change.action == .drop {
          ws.columnOptions.invalidate(shape.table)
        }
      }
      if let alteration = change.alteration {
        if alteration == .comment { continue }
        for node in ws.tableNodes(shape) {
          node.resetDetails(in: ws.tree, reuseGroups: true)
          if ws.tree.isItemExpanded(node) { expanded.append((ws, node)) }
        }
      } else {
        for item in targets { ws.resetTableCount(item, replacing: change.action != .empty) }
      }
      for tab in ws.tabs where id != "demo" || tab === source {
        if change.action == .rename { tab.tableDefinitionChanged(destination) }
        tab.tableDefinitionChanged(shape, keysOnly: change.alteration == .keys,
          renamed: change.action == .rename ? destination : nil, emptied: change.action == .empty)
      }
      if change.action == .rename { ws.refreshPageStrip() }
      if change.alteration == nil, change.action != .empty, SQL.sameName(ws.database, shape.database) {
        ws.reloadTableDirectory(selecting: ws === self && reveal && change.action != .drop ? destination.table : nil)
      }
    }
    if current === source { updateCatalogStatus(L("tableChange.applied", ["name": destination.target])) }
    if change.action == .empty { source.refreshEmptiedTable(shape) }
    // Let the inspector request SHOW FULL COLUMNS first. The tree can use
    // its six-column projection from the same flight or cache entry.
    completed()
    for (ws, node) in expanded where ws.tree.isItemExpanded(node) { ws.requestChildren(node) }
  }
}

extension QueryPane {
  func tableDefinitionChanged(_ shape: TableShape, keysOnly: Bool = false, renamed destination: TableShape? = nil,
    emptied: Bool = false) {
    let bound = SQL.sameName(dbName, shape.database) && SQL.sameName(tableName, shape.table)
    let showing = SQL.sameName(tableSnapshot?.request.shape.target, shape.target)
    let reading = previewLoading && mode == "classic.table_data" && SQL.sameName(previewTarget, shape.target)
    guard bound || showing || reading else { return }
    if reading {
      // A completed empty supersedes a pending refresh. Only a user stop
      // should suppress the first-page read for a mounted table.
      let superseded = emptied && showing && stoppedPreview == nil && previewStop == nil
      let reader = previewReader
      requestNumber += 1
      reader?.cancel()
      if !superseded {
        stoppedPreview = tableSnapshot?.request ?? tableBar.request
        finishStoppedPreview(PierError(L("structure.changed")))
      }
    }
    if bound {
      // The result still belongs to this table. Its draft must remain
      // visible and discardable even when it can no longer be written.
      let refreshResult = keysOnly && (!fields.isEmpty || resultKeys != .current)
      resultKeys = refreshResult ? .stale : .current
      fields = []
      pk = []
      refreshResultKeys()
      if isTablePage, let destination, !gridEditing.pending {
        previewTarget = nil
        tableSnapshot = nil
        catalogObject = nil
        if SQL.sameName(caption, shape.table) { caption = destination.table }
        bindTable(destination)
        if let title = workspace?.page(for: self)?.pausedTitle {
          title.stringValue = destination.target
        } else if mode == "classic.table_data", let previous = tableBar.request {
          let request = TablePreviewRequest(shape: destination, revision: previous.revision,
            refresh: previous.refresh, offset: previous.offset, limit: previous.limit,
            filter: previous.filter, sort: previous.sort)
          stoppedPreview = request
          previewTarget = destination.target
          tableBar.show(request, failed: true)
          finishStoppedPreview(PierError(L("structure.changed")))
        }
      }
    }
    if showing, tableSnapshot != nil {
      gridEditing.waitingFields = false
      if keysOnly {
        tableSnapshot?.fields = []
        tableSnapshot?.uniqueKey = []
        tableSnapshot?.rowIDColumn = nil
        tableSnapshot?.keys = .stale
        refreshTableKeys()
      } else {
        staleTableRequest = requestNumber
        tableSnapshot?.keys = .current
        tableSnapshot?.catalogState = .changed
        tableSnapshot?.emptied = emptied
      }
    }
    gridEditing.update()
  }
}
