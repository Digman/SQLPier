import AppKit

/// Captured at presentation, not at the end of a metadata lookup or alert.
struct TableTarget {
  weak var workspace: Workspace?
  weak var tab: QueryPane?
  let database: String
  private let id: String
  private let revision: Int

  init(_ ws: Workspace) {
    workspace = ws
    tab = ws.current
    database = ws.database
    id = ws.profile.str("id")
    revision = ws.profile.num("revision")
  }

  var matches: Bool {
    guard let ws = workspace, let tab, tab.workspace === ws, ws.owner?.active === ws, ws.current === tab,
      ws.profile.num("revision") == revision, SQL.sameName(ws.profile.str("id"), id),
      SQL.sameName(ws.database, database), SQL.sameName(tab.dbName, database)
    else { return false }
    return !ws.profile.flag("readonly") && !tab.closedSession && !tab.sessionLost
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
            // 先更新目录代次，再让结构卡片回读。否则本次保存的新定义会被判成过期回包。
            defer { completed() }
            if id == "demo" && ws.current !== tab {
              ws.invalidateInfo(from: tab)
              return
            }
            if SQL.sameName(ws.database, database), ws.profile.num("revision") == revision {
              ws.tableChanged(change, reveal: matches)
            } else { ws.invalidateInfo(from: tab) }
          case .rejected(let error):
            ws.invalidateInfo(from: tab)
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
    SchemaStore.shared.invalidate(in: ws, tab: tab)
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

  /// Invalidate metadata for the old identity without re-running arbitrary
  /// editor SQL. A server-side catalog can locate the destination by anchor.
  func tableChanged(_ change: TableChange, reveal: Bool) {
    let source = change.shape
    if change.action == .copy && !SQL.sameName(source.database, change.destinationDatabase) {
      invalidateInfo(from: current)
      updateCatalogStatus(L("tableChange.applied", [
        "name": SQL.qualified(change.destinationDatabase, change.destination),
      ]))
      return
    }
    for tab in tabs where SQL.sameName(tab.dbName, source.database) {
      if profile.str("id") == "demo" && tab !== current { continue }
      if SQL.sameName(tab.tableName, source.table), change.action != .copy,
        !tab.gridEditing.pending
      {
        if tab.isTablePage, change.action == .rename {
          tab.requestNumber += 1
          tab.previewTarget = nil
          tab.tableSnapshot = nil
          tab.catalogObject = nil
          if SQL.sameName(tab.caption, source.table) { tab.caption = change.destination }
          tab.bindTable(TableShape(database: source.database, table: change.destination,
                                   lite: source.lite, view: false))
        }
        tab.fields = []
        tab.pk = []
        tab.tableResult = false
        tab.gridEditing.update()
      }
    }
    if change.action == .rename { refreshPageStrip() }
    if reveal && change.action != .drop {
      search.stringValue = ""
      searchScope = .combined
      configureSearch()
    }
    if let node = tableNode, SQL.sameName(node.title, source.table), change.action != .copy {
      node.resetDetails(in: tree)
    }
    startBrowser(
      force: true, selecting: reveal && change.action != .drop ? change.destination : nil)
    let message = L("tableChange.applied", ["name": SQL.qualified(database, change.destination)])
    updateCatalogStatus(message)
  }
}
