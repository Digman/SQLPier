import AppKit

/// Bound to a specific table result and lease. The SQL preview may run a
/// nested event loop, so the target must be checked again after dismissal.
struct RowContext {
  let job: String, lease: String, target: String, session: String
  let revision: Int, generation: Int, request: Int, page: Int, set: Int
  let selection: IndexSet
  let verification: RowVerification
  enum Snapshot: Equatable {
    case loaded(FieldValue)
    case deferred(DeferredCell)
    init(_ raw: Any) {
      if let ref = raw as? DeferredCell {
        self = .deferred(ref)
      } else {
        self = .loaded(FieldValue(raw))
      }
    }
  }
  let selected: [[Snapshot]]
  let names: [String]

  init(_ tab: QueryPane) {
    job = tab.job
    lease = tab.lease
    session = tab.session
    revision = tab.profile.num("revision")
    generation = tab.generation
    request = tab.requestNumber
    page = tab.page
    set = tab.set
    target = tab.target
    let shape = TableShape(database: tab.dbName, table: tab.tableName, lite: tab.profile.lite, view: tab.isView)
    verification = RowVerification(shape: shape, fields: tab.fields, keys: tab.pk)
    names = tab.cols
    selection = tab.grid.selectedRowIndexes
    selected = tab.selectedRows.map { $0.map(Snapshot.init) }
  }

  func matches(_ tab: QueryPane) -> Bool {
    guard let ws = tab.workspace, ws.owner?.active === ws, ws.current === tab, ws.activeTool == nil,
      SQL.sameName(ws.database, tab.dbName), tab.canUseGrid, tab.baseTableMetadata, tab.typedPage,
      !tab.profile.flag("readonly"), !tab.statusUnknown, !lease.isEmpty, lease == tab.lease,
      job == tab.job, session == tab.session, target.utf8.elementsEqual(tab.target.utf8),
      revision == tab.profile.num("revision"), generation == tab.generation,
      request == tab.requestNumber, page == tab.page, set == tab.set,
      names.elementsEqual(tab.cols, by: SQL.sameName),
      selection == tab.grid.selectedRowIndexes
    else { return false }
    return tab.pk == verification.keys && verification.matches(tab.fields, step: 0)
      && selected == tab.selectedRows.map { $0.map(Snapshot.init) }
  }
}

/// Acknowledging one DML statement never schedules another write. A lost
/// page response can be re-read by job ID. Refresh only uses a fixed SELECT.
struct RowChange {
  let target: String
  let expected: Int
  let filter: String
  let sort: Int?
  let ascending: Bool
  var columnFilter: ColumnFilter?
  var affected: Int?
  var afterUpdate = false
  var keepRows: Bool { affected == nil || affected == expected }
  var cacheOrder: CacheOrder?
  var columns = [String]()

  var outcome: String {
    guard let n = affected else { return L("row.unknown") }
    return L(
      n == expected ? "row.affected" : "row.partial",
      ["n": String(n), "expected": String(expected)])
  }
}

extension QueryPane {
  func quickModes(_ column: Int) -> [RowMutation.Mode] {
    guard allowsRowAction(8, column: column), fields.indices.contains(column) else { return [] }
    return RowMutation.quickModes(fields[column], primary: pk.contains(column), lite: profile.lite)
  }

  func presetRow(_ mode: RowMutation.Mode, column: Int) {
    guard quickModes(column).contains(mode) else { return }
    let context = RowContext(self)
    withValues(selectedRows, columns: IndexSet(cols.indices)) { tab, values in
      guard context.matches(tab), tab.quickModes(column).contains(mode) else { return }
      tab.openRow(.update, resolved: values, prefer: column, preset: mode)
    }
  }

  func openRow(
    _ action: RowMutation.Action, resolved: Cells? = nil, prefer: Int? = nil,
    preset: RowMutation.Mode? = nil
  ) {
    guard let parent = window, parent.attachedSheet == nil, rowSheet == nil else { return }
    let chosen = resolved ?? selectedRows
    guard action == .insert || !chosen.containsDeferred else {
      notice(L("large.requiresRead"))
      return
    }
    if action == .update && !RowBudget.changes.contains(chosen.count) {
      notice(L("row.batchLimit"))
      return
    }
    guard action != .duplicate || chosen.count == 1 else {
      notice(L("row.select"))
      return
    }
    let context = RowContext(self)
    guard context.matches(self) else {
      notice(L("row.stale"))
      return
    }
    do {
      var model = try RowMutation(
        action: action, target: target, lite: profile.lite, fields: fields,
        keys: pk, row: action == .insert ? nil : chosen.first, inlineLimit: inlineLimit,
        additionalRows: action == .update ? Array(chosen.dropFirst()) : [])
      if let preset {
        guard action == .update, let prefer, model.columns.indices.contains(prefer),
          quickModes(prefer).contains(preset), model.modes(at: prefer).contains(preset)
        else { throw RowMutation.Issue("row.stale") }
        model.inputs[prefer] = .init(mode: preset)
      }
      let sheet = RowEditor(self, context: context, model: model)
      if action == .update, let prefer, model.columns.indices.contains(prefer),
        !model.columns[prefer].rule.generated, !model.columns[prefer].primary
      {
        sheet.reload(prefer: prefer)
      }
      rowSheet = sheet
      parent.beginSheet(sheet.panel) { [weak self] _ in self?.rowSheet = nil }
    } catch let issue as RowMutation.Issue {
      notice(L(issue.key))
    } catch { notice(error.localizedDescription) }
  }

  @discardableResult
  func reviewChange(
    _ sql: String, context: RowContext, expected: Int, close: @escaping () -> Void = {}
  )
    -> Bool
  {
    guard context.matches(self) else {
      notice(L("row.stale"))
      return false
    }
    let packet: RPC.Prepared
    do {
      packet = try startRequest(sql, origin: .rowEditor)
    } catch {
      notice(L("query.notSent"), error.localizedDescription)
      return false
    }
    let review = SQLReview(
      sql, table: tableName, expected: expected, profile: profile, database: dbName)
    guard review.run() else { return false }
    guard context.matches(self) else {
      notice(L("row.stale"))
      return false
    }
    guard rowCheck == nil else { return false }
    let editor = rowSheet
    let state = rowReadback(expected: expected, update: editor?.model.action == .update)
    verifyRow(context, step: 0) { [weak self] error in
      guard let self else { return }
      guard error == nil, context.matches(self),
        editor == nil
          || (self.rowSheet === editor && editor?.panel.sheetParent != nil
            && (try? editor?.model.statement())?.utf8.elementsEqual(sql.utf8) == true)
      else {
        let note = error?.localizedDescription ?? L("row.stale")
        self.summary.stringValue = note
        self.summary.toolTip = note
        if let editor {
          editor.setChecking(false, problem: note)
        } else {
          notice(L("row.notSent"), note)
        }
        return
      }
      close()
      self.runSQL(sql, origin: .rowEditor, change: state, reviewed: packet)
    }
    return true
  }

  private func verifyRow(_ context: RowContext, step: Int, finish: @escaping (Error?) -> Void) {
    let verification = context.verification
    guard let query = verification.query(step) else { finish(nil); return }
    let check = CatalogReader(
      profile: profile, database: dbName, sql: query, borrowing: (session, lease))
    let editor = rowSheet
    rowCheck = check
    pendingCancel = false
    pendingStart = true
    running = true
    summary.stringValue = L("row.checkFields")
    editor?.setChecking(true)
    workspace?.updateRun()
    var fields = Cells()
    check.onFinish = { [weak self, weak check] error in
      guard let self, let check, self.rowCheck === check else { return }
      if check.lostLease { self.markDisconnected() }
      self.rowCheck = nil
      self.running = false
      self.pendingStart = false
      self.workspace?.updateRun()
      editor?.setChecking(false)
      if self.pendingCancel {
        self.pendingCancel = false
        self.summary.stringValue = error?.localizedDescription ?? L("row.cancelled")
      }
    }
    check.start { [weak self] batch, done, error in
      guard let self else { return }
      fields += batch
      guard done else { return }
      guard error == nil, verification.matches(fields, step: step), context.matches(self) else {
        finish(error ?? PierError(L("row.stale")))
        return
      }
      self.verifyRow(context, step: step + 1, finish: finish)
    }
  }

  func rowReadback(expected: Int, update: Bool, affected: Int? = nil) -> RowChange {
    RowChange(
      target: target, expected: expected, filter: filter.stringValue,
      sort: sortIndex, ascending: ascending, columnFilter: columnFilter,
      affected: affected, afterUpdate: update, cacheOrder: cacheOrder, columns: cols)
  }

  func invalidatePreview(keepCells: Bool = false) {
    if keepCells && grid.waitingRows == nil {
      waitingNavigation = (visiblePages, logicalPages && pages > 0, displayedOrder)
      grid.waitForRows()
    }
    let old = job
    job = ""
    refreshedRows = nil
    tableResult = false
    queryWasTable = false
    typedPage = false
    resultCount = 0
    page = 0
    pages = 0
    set = 0
    back.isEnabled = false
    next.isEnabled = false
    invalidateFilter()
    rows.removeAll()
    if keepCells {
      gridVersion += 1
      display.removeAll()
    } else {
      renderGrid()
      pager.stringValue = ""
    }
    if !old.isEmpty { RPC.send(["op": "release", "job": old]) { _ in } }
  }

  func finishRowChange(_ result: Object) {
    guard var change = rowChange, !running else { return }
    rowChange = nil
    guard !failed else {
      rowChangeFailed(change, message)
      return
    }
    if change.affected == nil {
      guard result["affected"] is NSNumber, result.num("sets") == 1,
        !result.flag("outcomeUnknown"), !closedSession, !lease.isEmpty, SQL.sameName(change.target, target)
      else {
        rowChangeFailed(change, L("ui.invalid_result"))
        return
      }
      let affected = result.num("affected")
      change.affected = affected
      guard !sessionLost else {
        rowChangeFailed(change, message)
        return
      }
      let partial = affected != change.expected
      if affected > 0 {
        let shape = TableShape(database: dbName, table: tableName, lite: profile.lite, view: false)
        recordGridWrite(shape, changesCount: partial || !change.afterUpdate)
      }
      if partial {
        change.afterUpdate = false
        gridEditing.returnTo = nil
      }
      message = change.outcome + " · " + message
      messages.record(
        job: job, text: message, sql: lastSQL,
        failed: change.affected != change.expected || sessionLost)
      runSQL("SELECT * FROM \(change.target) LIMIT 1000;", table: true, change: change)
    } else {
      filter.stringValue = change.filter
      columnFilter = change.columnFilter
      // A lost start reply releases the mounted views. The recovered job
      // can still restore ordering if the source columns are unchanged.
      let sameColumns = change.columns.elementsEqual(cols, by: SQL.sameName)
      cacheOrder = change.keepRows && sameColumns ? change.cacheOrder : nil
      sortIndex = sameColumns ? change.sort : nil
      ascending = change.ascending
      let outcome = change.outcome + " · " + L("row.reload")
      refreshedRows = (outcome, change.affected != change.expected)
      message = outcome + " · " + message
      messages.record(
        job: job, text: message, sql: lastSQL,
        failed: change.affected != change.expected || sessionLost)
      applyFilter()
      if mode == "ui.messages" { showSection(mode) }
    }
  }

  func rowChangeFailed(_ change: RowChange, _ detail: String) {
    rowChange = nil
    gridEditing.returnTo = nil
    if grid.waitingRows != nil { reloadGridRows() }
    let prefix =
      change.affected == nil ? L("row.unknown") : change.outcome + " · " + L("row.noReload")
    message = prefix + " · " + detail
    if job.isEmpty {
      messages.deliveryFailure = message
    } else {
      messages.record(job: job, text: message, sql: lastSQL, failed: true)
    }
    if bottom.isHidden {
      bottom.isHidden = false
      divider.adjustSubviews()
    }
    summary.stringValue = message
    summary.toolTip = message
    summary.textColor = .systemRed
    showSection("ui.messages")
    summary.stringValue = message
  }
}
