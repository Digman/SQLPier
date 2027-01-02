import AppKit

/// Each host supplies its own menu and selection policy. Import previews
/// without a host keep AppKit's standard behavior.
final class PreviewTable: FieldTable {
  #if SQLPIER_UI_TESTS
    var changedRows: IndexSet?
    override func reloadData(forRowIndexes rows: IndexSet, columnIndexes columns: IndexSet) {
      changedRows?.formUnion(rows)
      super.reloadData(forRowIndexes: rows, columnIndexes: columns)
    }
  #endif
  weak var output: QueryPane?
  lazy var layoutState = TableColumns(self)
  weak var profilePane: ProfilerPane?
  weak var info: InfoPane?
  weak var structure: Structure?
  var fieldColumn = 0 {
    didSet { if oldValue != fieldColumn { output?.gridEditing.update() } }
  }

  override func selectAll(_ sender: Any?) {
    guard structure == nil || waitingRows == nil else { return }
    if output?.gridEditing.selectAll(in: self) != true { super.selectAll(sender) }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    // The table starts inline editing. Text already being edited and the
    // embedded buttons handle their own clicks unless a readback is pending.
    if structure != nil, hit != nil, waitingRows != nil || hit is InlineColumnCell { return self }
    return hit
  }

  override func scrollColumnToVisible(_ column: Int) {
    super.scrollColumnToVisible(column)
    if column > 0, output != nil { layoutState.uncover(column) }
  }

  override func mouseDown(with event: NSEvent) {
    guard acceptsGridInput else { return }
    info?.tab?.workspace?.owner?.selectFocus(self)
    if let structure, structure.acceptsInlineInput,
      event.modifierFlags.intersection([.control, .command, .shift, .option]).isEmpty {
      let point = convert(event.locationInWindow, from: nil)
      if handleInsertion(event, at: point, add: structure.appendInlineColumn) { return }
      let line = row(at: point)
      if line >= 0, let field = structure.fieldAt(column(at: point)), !field.toggle,
        field != .charset, field != .collation,
        structure.inlineColumns?.supports(structure.sourceRow(line), field) == true {
        structure.beginInline(line, field)
        return
      }
    }
    if let output {
      output.workspace?.owner?.selectFocus(self)
      let index = column(at: convert(event.locationInWindow, from: nil))
      let hit = row(at: convert(event.locationInWindow, from: nil))
      if output.gridEditing.handleMouseDown(event, in: self, row: hit, column: sourceIndex(index)) { return }
      if !output.gridEditing.move(to: hit, column: sourceIndex(index)) { return }
      if tableColumns.indices.contains(index) { fieldColumn = index }
    }
    super.mouseDown(with: event)
  }

  override func keyDown(with event: NSEvent) {
    guard acceptsGridInput else { return }
    if output?.gridEditing.key(event) == true { return }
    if let output, output.previewActive, selectedRow >= 0, Chord(event) == Chord("\r", []) {
      output.inspectPreview(row: selectedRow, column: fieldColumn)
      return
    }
    if let structure, structure.acceptsInlineInput, selectedRow >= 0 {
      let chord = Chord(event)
      if chord == Chord("\r", []) || chord == .function(2) {
        structure.beginInline(selectedRow, .name)
        return
      }
    }
    super.keyDown(with: event)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard acceptsGridInput else { return nil }
    let point = convert(event.locationInWindow, from: nil)
    if let info {
      info.tab?.workspace?.owner?.selectFocus(self)
      window?.makeFirstResponder(self)
      return info.menu(for: self, row: row(at: point), column: column(at: point))
    }
    if let structure {
      window?.makeFirstResponder(self)
      return structure.metadataMenu(row: row(at: point), column: column(at: point))
    }
    if let profilePane {
      profilePane.tab?.workspace?.owner?.selectFocus(self)
      window?.makeFirstResponder(self)
      return profilePane.rowMenu(row: row(at: point), column: column(at: point))
    }
    guard let tab = output, tab.previewActive else { return super.menu(for: event) }
    tab.workspace?.owner?.selectFocus(self)
    if !tab.gridEditing.move(to: row(at: point), column: sourceIndex(column(at: point))) { return nil }
    window?.makeFirstResponder(self)
    return tab.previewMenu(row: row(at: point), column: column(at: point))
  }

  @objc(paste:) func pasteCells(_ sender: Any?) {
    guard let tab = output, tab.previewActive, tab.gridEditing.browsing else { return }
    tab.gridEditing.pasteBlock(insert: selectedRow < 0)
  }

  @objc(copy:) func copySelectedRows(_ sender: Any?) {
    if let info { info.copyRows(self); return }
    if let structure {
      structure.grid.copy(.rows(false), column: nil)
      return
    }
    if let profilePane {
      profilePane.copyRows()
      return
    }
    guard let tab = output, tab.previewActive else { return }
    tab.preview.copy(.rows(false), column: nil)
  }
}

extension PreviewGrid {
  func copy(
    _ operation: GridCopy, row clickedSourceRow: Int? = nil, column: Int?,
    to board: NSPasteboard = .general
  ) {
    guard table.structure == nil || table.waitingRows == nil, table.output?.previewPaging != true else { return }
    let columns = table.tableColumns.filter { $0.identifier.rawValue != "#" }
    func valueAt(_ row: Int, _ index: Int) -> Any {
      let original = rows[row][index]
      if let structure = table.structure, structure.page == 0, structure.inlineColumns == nil,
        index == InlineColumns.Field.nullable.index(lite: structure.shape.lite) {
        return L(InlineColumns.Field.nullable.checked(cellText(original).uppercased()) ? "structure.yes" : "structure.no")
      }
      return table.structure?.inlineColumns?.copyValue(row, index: index, original: original)
        ?? original
    }
    let order = columns.compactMap { Int($0.identifier.rawValue) }
    let titles = columns.map(\.title)
    guard !columns.isEmpty, order.count == columns.count else { return }
    switch operation {
    case .cell:
      guard let column, table.tableColumns.indices.contains(column), let r = clickedSourceRow,
        rows.indices.contains(r)
      else { return }
      let key = table.tableColumns[column].identifier.rawValue
      if key == "#" { QueryPane.publishText(String(r + 1), to: board) }
      else if let index = Int(key), rows[r].indices.contains(index) {
        let value = valueAt(r, index)
        if value is DeferredCell {
          guard let tab = table.output, tab.preview === self, tab.mode == "classic.table_data" else { return }
          tab.withValues([rows[r]], columns: [index], board: board) { _, resolved in
            QueryPane.publishText(cellText(resolved[0][index]), to: board)
          }
        } else {
          QueryPane.publishText(cellText(value), to: board)
        }
      }
    case .name:
      guard let column, table.tableColumns.indices.contains(column) else { return }
      QueryPane.publishText(table.tableColumns[column].title, to: board)
    case .names:
      QueryPane.publishText(titles.map(SQL.ident).joined(separator: ", "), to: board)
    case .visible, .rows, .selection:
      let indices: IndexSet
      let headers: Bool
      switch operation {
      case .rows(let h), .selection(let h):
        indices = table.selectedRowIndexes.intersection(IndexSet(rows.indices))
        headers = h
      default:
        indices = IndexSet(rows.indices)
        headers = false
      }
      guard !indices.isEmpty, indices.allSatisfy(rows.indices.contains),
        indices.allSatisfy({ row in order.allSatisfy(rows[row].indices.contains) })
      else { return }
      if let tab = table.output, tab.preview === self, tab.mode == "classic.table_data" {
        guard tab.previewActive, let page = tab.tableSnapshot else { return }
        let typed = page.typed
        tab.withValues(indices.map { rows[$0] }, columns: IndexSet(order), board: board) { _, resolved in
          let data = GridTransfer(names: titles, rows: resolved.map { row in order.map { FieldValue(row[$0]) } })
          do { try data.write(to: board, headers: headers, typed: typed) }
          catch { notice(error.localizedDescription) }
        }
      } else {
        let data = GridTransfer(
          names: titles, rows: indices.map { row in order.map { FieldValue(valueAt(row, $0)) } })
        do { try data.write(to: board, headers: headers, typed: false) }
        catch { notice(error.localizedDescription) }
      }
    }
  }
}

extension QueryPane {
  @objc func inspectPreviewClicked() {
    if gridEditing.visible {
      gridEditing.begin(preview.table.clickedRow, preview.table.sourceIndex(preview.table.clickedColumn))
    } else {
      inspectPreview(row: preview.table.clickedRow, column: preview.table.clickedColumn)
    }
  }

  func inspectPreview(row: Int, column: Int) {
    guard previewActive, !previewPaging, preview.rows.indices.contains(row),
      preview.table.tableColumns.indices.contains(column), let workspace,
      workspace.current === self, workspace.activeTool == nil, workspace.owner?.active === workspace
    else { return }
    preview.table.fieldColumn = column
    inspect(row: row, column: column)
  }

  func previewMenu(row: Int, column: Int) -> NSMenu {
    let menu = NSMenu()
    guard previewActive, !previewPaging else { return menu }
    let rows = preview.rows
    let table = preview.table
    let field = table.sourceIndex(column)
    let validRow = rows.indices.contains(row)
    let cell = validRow && table.tableColumns.indices.contains(column)
    if validRow && !table.selectedRowIndexes.contains(row) {
      table.selectRowIndexes([row], byExtendingSelection: false)
    }
    let selected = table.selectedRowIndexes
    let order = table.tableColumns.map(\.identifier)
    let request = requestNumber
    let source = mode
    if cell {
      table.fieldColumn = column
      menu.entry("ui.inspect_field", "sidebar.right") { [weak self] in
        self?.inspectPreview(row: row, column: column)
      }
      menu.divide()
    }
    if source == "classic.info", validRow { infoPane?.addColumnCopies(menu, row: row) }
    if source == "classic.table_data" {
      gridEditing.addMenu(menu, row: row, column: field, header: column < 0)
      menu.divide()
    }
    if validRow {
      let formatted: ((ResultFormat) -> Void)? = canExportPreview
        ? { [weak self] kind in self?.copyFormattedPreview(kind) } : nil
      _ = menu.addGridCopies(
        selected: selected.count, visible: rows.count, block: false, cell: cell, formatted: formatted
      ) {
        [weak self] action in
        self?.preview.copy(action, row: row, column: column)
      }
    } else if !rows.isEmpty {
      menu.entry("grid.copyPreview", "doc.on.doc") { [weak self] in
        self?.preview.copy(.visible, column: nil)
      }
    }
    if source == "classic.table_data" && !gridEditing.pending {
      menu.divide()
      let value = cell && !(rows[row][field] is DeferredCell) ? FieldValue(rows[row][field]) : nil
      tableBar.filtering.addCommands(to: menu, column: cell ? field : nil, value: value)
      if cell, let child = tableSortMenu(for: table.tableColumns[column], onHeader: false) {
        let item = NSMenuItem(title: child.title, action: nil, keyEquivalent: "")
        item.identifier = .init("tableSort.title")
        item.submenu = child
        menu.addItem(item)
      }
    }
    if !rows.isEmpty {
      menu.divide()
      menu.entry("ui.select_all", "checklist") { [weak table] in table?.selectAll(nil) }
      menu.entry("ui.find", "magnifyingglass") { [weak self] in self?.findInPreview() }
      if !previewFind.isHidden && !previewFind.search.stringValue.isEmpty {
        menu.entry("menu.next") { [weak self] in self?.findInPreview(step: 1) }
        menu.entry("grid.previousMatch") { [weak self] in self?.findInPreview(step: -1) }
      }
    }
    if !validRow {
      menu.divide()
      addPreviewCommands(menu, source, onHeader: false)
    } else if let ws = workspace, let shape = ws.browserShape {
      requirePreviewTarget(menu, ws, shape, source: source)
    } else { return NSMenu() }
    menu.requireTarget { [weak self] in
      guard let self, self.previewActive, self.mode == source, self.requestNumber == request,
        self.preview.table.selectedRowIndexes == selected,
        self.preview.table.tableColumns.map(\.identifier) == order
      else { return false }
      return true
    }
    return menu
  }

  func outputMenu(_ key: String, index: Int? = nil) -> NSMenu {
    let menu = NSMenu()
    workspace?.owner?.selectFocus(self)
    if key == "classic.profiler" { return reportMenu() }
    if ["classic.table_data", "classic.info"].contains(key) {
      addPreviewCommands(menu, key)
      return menu
    }
    let canShow = !running && !pendingStart && !pageLoading && canSwitchOutput
    let number = requestNumber
    let currentJob = job
    if let index {
      menu.entry("grid.showData", "tablecells", canShow) { [weak self] in
        self?.showResult(index, text: false)
      }
      menu.entry("grid.showText", "text.alignleft", canShow) { [weak self] in
        self?.showResult(index, text: true)
      }
      menu.requireTarget { [weak self] in self?.canSwitchOutput == true }
      if index == set && canUseGrid {
        menu.divide()
        addCompleteResult(menu)
        menu.entry("ui.export_results", "square.and.arrow.up") { [weak self] in self?.exportRows() }
      }
    } else {
      menu.entry("grid.showSection", "sidebar.right", canShow) { [weak self] in
        self?.showSection(key)
      }
      menu.requireTarget { [weak self] in self?.canSwitchOutput == true }
      if key == "ui.history" || key == "ui.messages" {
        addOutputActions(menu, key: key)
      } else if !lastSQL.isEmpty {
        menu.entry("ctx.copySQL", "doc.on.doc") { [weak self] in
          if let self { clipboard(self.lastSQL) }
        }
      }
    }
    menu.requireTarget { [weak self] in
      guard let self, self.job == currentJob, self.requestNumber == number,
        let ws = self.workspace, ws.current === self, ws.activeTool == nil, ws.owner?.active === ws,
        self.window?.attachedSheet == nil, !self.running, !self.pageLoading, !self.pendingStart
      else { return false }
      return true
    }
    return menu
  }

  private func addPreviewCommands(_ menu: NSMenu, _ source: String, onHeader: Bool = true) {
    guard let ws = workspace else { return }
    guard let shape = ws.browserShape else {
      menu.entry("grid.openBrowser", "sidebar.left") { [weak ws] in ws?.owner?.focus(.objects) }
      menu.requireTarget { [weak self, weak ws] in
        guard let self, let ws else { return false }
        return ws.current === self && ws.activeTool == nil && ws.owner?.active === ws && self.window?.attachedSheet == nil
      }
      return
    }
    let available = !running && !pendingStart && !pageLoading
    let active = source == mode
    let showing = active && previewActive && SQL.sameName(previewTarget, shape.target)
    if onHeader {
      menu.addItem(NSMenuItem(title: shape.target, action: nil, keyEquivalent: ""))
      menu.divide()
    }
    menu.entry(
      active ? "grid.refreshPreview" : "grid.showSection",
      active ? "arrow.clockwise" : "sidebar.right", available && canSwitchOutput && (!active || canRefreshView)
    ) { [weak self] in
      if active { self?.refreshView(source) } else { self?.showSection(source) }
    }
    if onHeader { menu.requireTarget { [weak self] in self?.canSwitchOutput == true } }
    if onHeader, let node = ws.browserNode {
      let counting = ws.counts.counting(node)
      menu.entry(
        counting ? "counts.cancel" : "ctx.count", counting ? "stop.circle" : "number", available
      ) { [weak ws, weak node] in
        guard let ws, let node, ws.browserNode === node, ws.counts.counting(node) == counting else {
          return
        }
        if counting { ws.counts.cancel() } else { ws.counts.exact(browser: true) }
      }
    }
    if onHeader && showing {
      menu.entry("grid.copyPreview", "doc.on.doc", !previewPaging && !preview.rows.isEmpty) { [weak self] in
        self?.preview.copy(.visible, column: nil)
      }
      if source == "classic.table_data" {
        tableBar.filtering.addCommands(to: menu)
        tableBar.addSizes(to: menu.group("browse.size"))
      }
    }
    if onHeader && active && source == "classic.table_data" { addClearTableSort(to: menu) }
    if onHeader {
      menu.entry("menu.stickyTab", "plus.square.on.square", available) { [weak ws] in
        ws?.openTable(shape)
      }
      menu.divide()
      menu.entry("structure.open", "tablecells", available) { [weak ws] in
        ws?.presentStructure(shape)
      }
      menu.entry("structure.copy", "doc.on.doc", available) { [weak self, weak ws] in
        if source == "classic.info", active { self?.infoPane?.copyDefinition(.ddl) }
        else { ws?.copyDefinition(browser: true) }
      }
    }
    requirePreviewTarget(menu, ws, shape, source: source)
  }

  private func requirePreviewTarget(_ menu: NSMenu, _ ws: Workspace, _ shape: TableShape, source: String) {
    let active = source == mode
    let request = requestNumber
    let generation = ws.refreshID
    menu.requireTarget { [weak self, weak ws] in
      guard let self, let ws, ws.current === self, ws.activeTool == nil, ws.owner?.active === ws,
        SQL.sameName(ws.browserShape?.target, shape.target), ws.browserShape?.view == shape.view,
        ws.refreshID == generation, source != "classic.info" || !active || self.infoPane?.current == true,
        !self.pendingStart, !self.running, !self.pageLoading, self.requestNumber == request,
        self.window?.attachedSheet == nil
      else { return false }
      return true
    }
  }
}
