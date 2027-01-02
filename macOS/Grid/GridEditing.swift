import AppKit

/// The edit strip belongs to a single pane, not to the currently focused
/// window. The same draft and action checks serve both of its table grids.
final class GridEditing: NSView, NSTextFieldDelegate {
  unowned let tab: QueryPane
  struct Draft {
    let id = UUID()
    let source: GridSource
    let row: Int
    var model: RowMutation
    var metadataChanged = false
    var replacements = [Int: FieldReplacement]()
    var dirty: Bool { model.dirty || !replacements.isEmpty }
  }
  struct Destination {
    let row: Int
    let column: Int
    var edit = false
    private(set) var key = [(Int, FieldValue)]()
    private var original: RowVerification?

    init(row: Int, column: Int, edit: Bool = false) {
      self.row = row
      self.column = column
      self.edit = edit
    }

    /// A write may move or remove the source or the destination in a filtered
    /// or sorted page. Only resume typing if the exact destination survived.
    func anchored(in rows: Cells, source: RowVerification) -> Self {
      var target = self
      target.original = source
      let keys = source.keys
      if rows.indices.contains(row), !keys.isEmpty,
        keys.allSatisfy({
          rows[row].indices.contains($0) && !(rows[row][$0] is NSNull)
            && !(rows[row][$0] is DeferredCell)
        })
      {
        target.key = keys.map { ($0, FieldValue(rows[row][$0])) }
      } else {
        target.edit = false
      }
      return target
    }

    func resolved(in rows: Cells, source: RowVerification?) -> Self? {
      // Offsets refer to source fields, not the user's visual column order.
      // A new schema can put the old key value in an unrelated column.
      guard !rows.isEmpty, let original, let source, original.keys == source.keys,
        SQL.sameName(original.shape.target, source.shape.target),
        original.matches(source.fields, step: 0)
      else { return nil }
      if !key.isEmpty {
        var match: Int?
        for i in rows.indices
        where key.allSatisfy({ index, value in
          rows[i].indices.contains(index) && !(rows[i][index] is DeferredCell)
            && FieldValue(rows[i][index]) == value
        }) {
          if match != nil { return nil }
          match = i
        }
        if let match { return Self(row: match, column: column, edit: edit) }
      }
      return Self(row: min(max(row, 0), rows.count - 1), column: column)
    }
  }
  var draft: Draft?
  var returnTo: Destination?
  var requestedCell: Destination?
  var operation: GridSave?
  var borrowed: CatalogReader?
  var waitingFields = false
  var editor: NSTextField?
  var editorChanged = false
  var editingColumn = 0
  var originalInput = ""
  var message = ""
  var error = false
  var needsManualSave = false
  var uncertain: Bool { operation?.unknown == true }
  var returnPage = 0
  var saving: Bool { operation != nil }
  var pending: Bool { draft != nil || saving || uncertain }
  var browsing: Bool { tab.mode == "classic.table_data" }
  var checkingFields: Bool {
    if !browsing { return tab.fetchingFields }
    if case .reading = tab.tableSnapshot?.keys { return true }
    return waitingFields
  }
  var table: EditableTable { browsing ? tab.preview.table : tab.grid }
  var rows: Cells { browsing ? tab.preview.rows : tab.display }
  var column: Int {
    browsing ? tab.preview.table.sourceIndex(tab.preview.table.fieldColumn) : (tab.grid.cellColumns.first ?? 0)
  }
  func visualColumn(_ field: Int) -> Int { browsing ? tab.preview.table.visualIndex(field) : field }
  func displayedFields(_ count: Int) -> [Int] {
    browsing ? tab.preview.table.visibleFields.filter { $0 >= 0 && $0 < count } : Array(0..<count)
  }
  var visible: Bool {
    (browsing && !tab.preview.boxView.isHidden)
      || (tab.mode.isEmpty && !tab.textMode && (tab.tableResult || tab.grid.waitingRows != nil) && !tab.tableName.isEmpty)
  }
  var active: Bool {
    guard let ws = tab.workspace else { return false }
    return ws.activeTool == nil && ws.current === tab && ws.owner?.active === ws && tab.window?.attachedSheet == nil
  }
  var ready: Bool {
    active && draft?.metadataChanged != true && table.waitingRows == nil && !tab.sampleWriting && tab.sampleReads.isEmpty
      && !tab.running && !tab.pageLoading && !tab.pendingStart && !tab.previewLoading
      && !tab.closedSession && !tab.sessionLost && !saving && !uncertain && borrowed == nil
      && tab.filterRead == nil && !tab.missingReceipt && !tab.statusUnknown
  }
  var hasEdits: Bool {
    guard let draft else { return false }
    return draft.model.action != .update || draft.dirty || editorChanged
  }

  let status = label("", InterfaceType.caption)
  let divider = Panel(Design.rule)
  lazy var editCell = Button(icon: "pencil", tip: L("ui.edit_cell")) { [weak self] in
    guard let self else { return }
    begin(table.selectedRow, column)
  }
  lazy var addRow = Button(icon: "plus", tip: L("ui.insert_row")) { [weak self] in self?.insert() }
  lazy var duplicate = Button(icon: "plus.square.on.square", tip: L("ui.duplicate_row")) {
    [weak self] in self?.insert(copy: true)
  }
  lazy var delete = Button(icon: "trash", tip: L("ui.delete_selected_rows")) { [weak self] in
    self?.remove()
  }
  lazy var revert = Button(L("gridEdit.revert"), "arrow.uturn.backward", tip: L("gridEdit.cancel"))
  {
    [weak self] in self?.discard()
  }
  lazy var save = Button(L("ui.save"), "checkmark", tip: L("gridEdit.save"), shortcut: "ui.save_sql_2") {
    [weak self] in self?.commit()
  }
  lazy var sql = Button("SQL", "chevron.left.forwardslash.chevron.right", tip: L("gridEdit.sql")) {
    [weak self] in self?.showStatement()
  }

  init(_ tab: QueryPane) {
    self.tab = tab
    super.init(frame: .zero)
    isHidden = true
    add(divider, editCell, addRow, duplicate, delete, status, sql, revert, save)
    for b in [sql, revert, save] {
      b.iconSize = 12
      b.font = InterfaceType.actionFont
    }
    editCell.showTip(ShortcutHints.text(L("ui.edit_cell"), [Chord("\r", []).label, Chord.function(2).label]))
    revert.showTip(ShortcutHints.text(L("gridEdit.cancel"), [Chord("\u{1b}", []).label]))
    addRow.toolTip = L("gridEdit.insertHint")
    save.contentTintColor = Design.positive
    status.lineBreakMode = .byTruncatingTail
    setAccessibilityLabel(L("ui.row_actions"))
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let w = bounds.width
    divider.box(0, bounds.height - 1, w, 1)
    let edge = ToolbarGeometry.button, y = (bounds.height - edge) / 2
    if uncertain {
      let h = ceil(status.intrinsicContentSize.height)
      status.box(8, floor((bounds.height - h) / 2), w - 12, h)
      return
    }
    for (i, b) in [editCell, addRow, duplicate, delete].enumerated() {
      b.iconBox(5 + CGFloat(i) * 30, y)
    }
    let narrow = w < 475
    if save.title.isEmpty != narrow {
      save.title = narrow ? "" : L("ui.save")
      revert.title = narrow ? "" : L("gridEdit.revert")
      for button in [save, revert] {
        button.style = narrow ? .icon : .action
        button.iconSize = narrow ? ToolbarGeometry.localIcon : 12
      }
    }
    let width: CGFloat = narrow ? edge : 76
    let height: CGFloat = narrow ? edge : 27
    save.box(w - width - 6, narrow ? y : 2, width, height)
    revert.box(save.frame.minX - width - DialogActions.iconGap, save.frame.minY, width, height)
    sql.box(revert.frame.minX - 66, 2, 62, 27)
    let textHeight = ceil(status.intrinsicContentSize.height)
    let textY = floor(editCell.frame.midY - textHeight / 2)
    let trailing = sql.isHidden ? revert.frame.minX : sql.frame.minX
    status.box(134, textY, max(0, trailing - 141), textHeight)
    positionEditor()
  }

  override func draw(_ dirtyRect: NSRect) {
    Design.chrome.setFill()
    bounds.intersection(dirtyRect).fill()
  }

  func reason(_ source: GridSource?) -> String {
    if tab.profile.flag("readonly") { return L("ui.read_only_connection") }
    if browsing ? tab.tableSnapshot?.request.shape.view == true : tab.isView {
      return L("structure.viewOnly")
    }
    if tab.sessionLost { return tab.lostCaption }
    if browsing, let issue = tab.tableSnapshot?.metadataIssue { return issue }
    if checkingFields { return L("row.checkFields") }
    guard let source else { return L("gridEdit.noMetadata") }
    if rows.isEmpty { return L("gridEdit.insertHint") }
    if source.keys.isEmpty { return L("gridEdit.noKey") }
    let selected = table.selectedRow
    if rows.indices.contains(selected),
      source.keys.contains(where: { rows[selected][$0] is NSNull })
    {
      return L("row.needKey")
    }
    return L("gridEdit.hint")
  }

  func update() {
    guard visible else { return }
    let available = !pending && table.waitingRows == nil
    if browsing {
      tab.preview.table.allowsColumnReordering = available && !tab.previewLoading && tab.tableSnapshot != nil
      tab.preview.table.layoutState.updatePin()
      tab.tableBar.setAvailable(available && !tab.previewLoading)
      tab.previewFind.search.isEnabled = available
    } else {
      tab.filter.isEnabled = available && !tab.running && !tab.failed && !tab.cols.isEmpty
      tab.clearCondition.isEnabled = available
      if tab.requestedPage == nil {
        if tab.sizeChoice.isEnabled != tab.canResizeResult { tab.sizeChoice.isEnabled = tab.canResizeResult }
        tab.back.isEnabled = available && !tab.pageLoading && tab.page > 0 && tab.visiblePages > 0
        tab.next.isEnabled = available && !tab.pageLoading && tab.page + 1 < tab.visiblePages
      }
    }
    let source = GridSource(tab)
    let idle = ready && source != nil && draft == nil
    let selection = table.selectedRowIndexes.intersection(IndexSet(rows.indices))
    let hasKeys = source?.keys.isEmpty == false
    let row = table.selectedRow
    let hasRecord =
      selection.count == 1 && hasKeys && rows.indices.contains(row)
      && source?.keys.allSatisfy { !(rows[row][$0] is NSNull) } == true
    if let source, ready, editor == nil, hasRecord || draft?.row == row,
      source.fields.indices.contains(column)
    {
      editCell.isEnabled =
        FieldRule(
          source.fields[column],
          primary: source.keys.contains(column), lite: source.shape.lite)?.generated == false
    } else {
      editCell.isEnabled = false
    }
    addRow.isEnabled = idle
    duplicate.isEnabled = idle && selection.count == 1
    delete.isEnabled = idle && hasKeys && RowBudget.changes.contains(selection.count)
    revert.isEnabled = draft != nil && !saving
    save.isEnabled = ready && hasEdits && source != nil
    // 回执不明时给提示留出整行，唯一可用的操作是右侧的回读。
    for button in [editCell, addRow, duplicate, delete, revert, save] { button.isHidden = uncertain }
    sql.isHidden = uncertain || !hasEdits
    sql.isEnabled = !saving
    if browsing, let notice = tab.stopNotice {
      status.stringValue = notice
    } else if table.waitingRows != nil {
      status.stringValue = L("ui.loading_2")
    } else if browsing && tab.tableSnapshot == nil {
      // A terminal write receipt survives the invalidated preview.
      status.stringValue = error && (tab.sessionLost || tab.closedSession) ? message : ""
    } else if browsing && tab.tableBar.activity != nil {
      status.stringValue = L(tab.previewPaging ? "browse.paging" : "browse.refreshing")
    } else if browsing && tab.staleTableRequest != nil && !pending && !error {
      status.stringValue = L(tab.tableSnapshot?.emptied == true ? "gridEdit.emptied" : "gridEdit.changedElsewhere")
    } else if draft != nil && !saving && !error && (checkingFields || source == nil || draft?.metadataChanged == true) {
      status.stringValue = L(checkingFields ? "row.checkFields" : "row.stale")
    } else if !message.isEmpty {
      status.stringValue = message
    } else if needsManualSave && draft != nil {
      status.stringValue = L("gridEdit.manual")
    } else if let draft, draft.model.action == .insert, !editorChanged, !draft.dirty {
      status.stringValue = L("gridEdit.newRow")
    } else {
      status.stringValue = hasEdits ? L("gridEdit.dirty") : reason(source)
    }
    status.textColor = error ? .systemRed : hasEdits ? Design.number : Design.muted
    status.toolTip = status.stringValue
    needsLayout = true
  }

  func note(_ text: String = "", problem: Bool = false) {
    message = text
    error = problem
    update()
  }

  func didLoad(_ page: TablePreview) {
    guard let ws = tab.workspace else { return }
    let request = page.request
    let editable = !request.shape.view && !tab.profile.flag("readonly") && page.typed
    // Only retry a stale column layout. A denied metadata request stays read-only until refresh.
    waitingFields = editable && page.fields.isEmpty && page.metadataIssue == nil
      && page.catalogState == .current && page.keys == .current
    requestedCell = nil
    let table = tab.preview.table
    table.setAccessibilityHelp(L("browse.read"))
    let destination = returnTo?.resolved(in: rows, source: GridSource(tab)?.verification)
    if returnTo != nil && destination == nil { table.deselectAll(nil) }
    returnTo = nil
    if let destination { focus(destination) }
    if destination == nil { note() } else { update() }
    guard editable else { return }
    guard waitingFields else {
      table.setAccessibilityHelp(reason(GridSource(tab)))
      resume(destination)
      return
    }
    let number = tab.requestNumber
    ws.readSchema(request.shape.editFieldsSQL) { [weak self] reply in
      guard let self, self.waitingFields, self.tab.requestNumber == number, self.tab.tableSnapshot?.snapshotID == page.snapshotID,
        self.tab.tableSnapshot?.catalogState == .current, self.tab.tableSnapshot?.keys == .current
      else { return }
      self.waitingFields = false
      do {
        guard let response = try reply.get() as? Object, !response.flag("truncated"),
          response.rows.count == page.columns.count,
          response.rows.allSatisfy({ $0.count >= (request.shape.lite ? 5 : 6) }),
          response.rows.map({ cellText($0[0]) }).elementsEqual(page.columns, by: SQL.sameName)
        else { throw PierError(L("gridEdit.noMetadata")) }
        self.tab.tableSnapshot?.fields = response.rows
        table.setAccessibilityHelp(self.reason(GridSource(self.tab)))
        // The original destination was discarded with its unverified
        // metadata. Only honor a new user action made on this page.
        self.fieldsReady(table)
        self.tab.workspace?.updateRun()
      } catch {
        self.note(error.localizedDescription, problem: true)
        self.tab.workspace?.updateRun()
      }
    }
  }

  func fieldsReady(_ view: NSTableView) {
    guard table === view else { return }
    // Compare the draft once on metadata delivery, never per keystroke.
    if let original = draft?.source, let current = GridSource(tab) {
      draft?.metadataChanged = !original.matches(current)
    }
    update()
    guard let cell = requestedCell else { return }
    requestedCell = nil
    if active, table.selectedRow == cell.row, column == cell.column {
      note()
      begin(cell.row, cell.column)
    }
  }

  var destinationPage: Int { min(returnPage, max(0, tab.visiblePages - 1)) }

  func resultLoaded() {
    guard !browsing, tab.tableResult, let target = returnTo, !tab.running,
      !tab.pageLoading, tab.rowChange == nil, tab.filterRead == nil
    else { return }
    if destinationPage != tab.page {
      tab.jump(destinationPage - tab.page)
      return
    }
    returnTo = nil
    returnPage = 0
    guard let resolved = target.resolved(in: rows, source: GridSource(tab)?.verification) else {
      table.deselectAll(nil)
      tab.grid.clearBlock()
      return
    }
    focus(resolved)
    resume(resolved)
  }

  private func resume(_ target: Destination?) {
    guard let target, target.edit, active, draft == nil, editor == nil,
      table.selectedRow == target.row, column == target.column,
      rows.indices.contains(target.row), table.tableColumns.indices.contains(target.column),
      !table.tableColumns[visualColumn(target.column)].isHidden
    else { return }
    begin(target.row, target.column)
  }

  func refreshFailed(_ error: Error) {
    guard returnTo != nil else { return }
    returnTo = nil
    tab.summary.stringValue = L("row.noReload") + " · " + error.localizedDescription
    tab.summary.toolTip = tab.summary.stringValue
  }

  func focus(_ destination: Destination) {
    guard !rows.isEmpty, table.tableColumns.indices.contains(destination.column) else { return }
    let index = min(max(destination.row, 0), rows.count - 1)
    if table.selectedRowIndexes != [index] { table.selectRowIndexes([index], byExtendingSelection: false) }
    // Ending a find can hide a temporarily revealed column. Never resume
    // editing it or point keyboard actions at a field the user cannot see.
    table.scrollRowToVisible(index)
    let visual = visualColumn(destination.column)
    guard !table.tableColumns[visual].isHidden else { return }
    setColumn(destination.column)
    table.scrollColumnToVisible(visual)
  }

  func setColumn(_ column: Int) {
    if browsing {
      tab.preview.table.fieldColumn = visualColumn(column)
    } else {
      tab.grid.cellColumns = IndexSet(integer: column)
    }
  }

  /// A click outside the grid must never silently discard an unfinished row.
  func canLeave() -> Bool {
    finishEditor()
    if saving || hasEdits || uncertain {
      if !saving && !uncertain { note(L("gridEdit.finish"), problem: true) }
      return false
    }
    return borrowed == nil
  }
}
