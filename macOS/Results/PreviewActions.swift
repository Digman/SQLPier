import AppKit

/// Each host supplies its own menu and selection policy. Import previews
/// without a host keep AppKit's standard behavior.
final class PreviewTable: NSTableView {
  weak var output: QueryPane?
  weak var profilePane: ProfilerPane?
  weak var structure: Structure?
  var fieldColumn = 0 {
    didSet { if oldValue != fieldColumn { output?.gridEditing.update() } }
  }

  override func selectAll(_ sender: Any?) {
    if output?.gridEditing.selectAll(in: self) != true { super.selectAll(sender) }
  }

  override func mouseDown(with event: NSEvent) {
    if let output {
      output.workspace?.owner?.selectFocus(self)
      let index = column(at: convert(event.locationInWindow, from: nil))
      let hit = row(at: convert(event.locationInWindow, from: nil))
      if output.gridEditing.handleDoubleClick(event, in: self, row: hit, column: index) { return }
      if !output.gridEditing.move(to: hit, column: index) { return }
      if tableColumns.indices.contains(index) { fieldColumn = index }
    }
    super.mouseDown(with: event)
  }

  override func keyDown(with event: NSEvent) {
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
    let point = convert(event.locationInWindow, from: nil)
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
    if !tab.gridEditing.move(to: row(at: point), column: column(at: point)) { return nil }
    window?.makeFirstResponder(self)
    return tab.previewMenu(row: row(at: point), column: column(at: point))
  }

  @objc(copy:) func copySelectedRows(_ sender: Any?) {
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
    let columns = table.tableColumns
    func valueAt(_ row: Int, _ index: Int) -> Any {
      let original = rows[row][index]
      return table.structure?.inlineColumns?.copyValue(row, index: index, original: original)
        ?? original
    }
    let order = columns.compactMap { Int($0.identifier.rawValue) }
    let titles = columns.map(\.title)
    guard !columns.isEmpty, order.count == columns.count else { return }
    switch operation {
    case .cell:
      guard let column, order.indices.contains(column), let r = clickedSourceRow,
        rows.indices.contains(r), rows[r].indices.contains(order[column])
      else { return }
      QueryPane.publishText(cellText(valueAt(r, order[column])), to: board)
    case .name:
      guard let column, titles.indices.contains(column) else { return }
      QueryPane.publishText(titles[column], to: board)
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
      let data = GridTransfer(
        names: titles, rows: indices.map { row in order.map { FieldValue(valueAt(row, $0)) } })
      do { try data.write(to: board, headers: headers, typed: false) } catch {
        notice(error.localizedDescription)
      }
    }
  }
}

extension QueryPane {
  @objc func inspectPreviewClicked() {
    if gridEditing.visible {
      gridEditing.begin(preview.table.clickedRow, preview.table.clickedColumn)
    } else {
      inspectPreview(row: preview.table.clickedRow, column: preview.table.clickedColumn)
    }
  }

  func inspectPreview(row: Int, column: Int) {
    guard previewActive, preview.rows.indices.contains(row),
      preview.table.tableColumns.indices.contains(column), let workspace,
      workspace.current === self, workspace.owner?.active === workspace
    else { return }
    preview.table.fieldColumn = column
    inspect(row: row, column: column)
  }

  func previewMenu(row: Int, column: Int) -> NSMenu {
    let menu = NSMenu()
    guard previewActive else { return menu }
    let rows = preview.rows
    let table = preview.table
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
    if source == "classic.table_data" {
      gridEditing.addMenu(menu, row: row, column: column, header: column < 0)
    }
    if validRow {
      _ = menu.addGridCopies(
        selected: selected.count, visible: rows.count, block: false, cell: cell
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
      let value = cell ? FieldValue(rows[row][column]) : nil
      tableBar.filtering.addCommands(to: menu, column: cell ? column : nil, value: value)
      if cell, let child = tableSortMenu(for: table.tableColumns[column]) {
        let item = NSMenuItem(title: child.title, action: nil, keyEquivalent: "")
        item.identifier = .init("tableSort.title")
        item.submenu = child
        menu.addItem(item)
      }
    }
    menu.divide()
    menu.entry("ui.select_all", "checklist", !rows.isEmpty) { [weak table] in table?.selectAll(nil)
    }
    menu.entry("ui.find", "magnifyingglass", !rows.isEmpty) { [weak self] in self?.findInPreview() }
    menu.entry("menu.next", "", !rows.isEmpty) { [weak self] in self?.findInPreview(next: true) }
    menu.divide()
    addPreviewCommands(menu, source, onHeader: false)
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
    let idle = !running && !pendingStart && !pageLoading
    let number = requestNumber
    let currentJob = job
    if let index {
      menu.entry("grid.showData", "tablecells", idle) { [weak self] in
        self?.textMode = false
        self?.showResult(index)
      }
      menu.entry("grid.showText", "text.alignleft", idle) { [weak self] in
        self?.textMode = true
        self?.showResult(index)
      }
      if index == set && canUseGrid {
        menu.divide()
        addCompleteResult(menu)
        menu.entry("ui.export_results", "square.and.arrow.up") { [weak self] in self?.exportRows() }
      }
    } else {
      menu.entry("grid.showSection", "sidebar.right", idle) { [weak self] in self?.showSection(key)
      }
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
        let ws = self.workspace, ws.current === self, ws.owner?.active === ws,
        self.window?.attachedSheet == nil, !self.running, !self.pageLoading, !self.pendingStart
      else { return false }
      return true
    }
    return menu
  }

  private func addPreviewCommands(_ menu: NSMenu, _ source: String, onHeader: Bool = true) {
    guard let ws = workspace else { return }
    guard let shape = ws.shape else {
      menu.entry("grid.openBrowser", "sidebar.left") { [weak ws] in ws?.owner?.focus(.objects) }
      menu.requireTarget { [weak self, weak ws] in
        guard let self, let ws else { return false }
        return ws.current === self && ws.owner?.active === ws && self.window?.attachedSheet == nil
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
      active ? "arrow.clockwise" : "sidebar.right", available && !(active && previewLoading)
    ) {
      [weak self] in self?.showSection(source, refresh: active)
    }
    if let node = ws.tableNode {
      let counting = ws.counts.counting(node)
      menu.entry(
        counting ? "counts.cancel" : "ctx.count", counting ? "stop.circle" : "number", available
      ) { [weak ws, weak node] in
        guard let ws, let node, ws.tableNode === node, ws.counts.counting(node) == counting else {
          return
        }
        if counting { ws.counts.cancel() } else { ws.counts.exact() }
      }
    }
    if onHeader && showing {
      menu.entry("grid.copyPreview", "doc.on.doc", !preview.rows.isEmpty) { [weak self] in
        self?.preview.copy(.visible, column: nil)
      }
      if source == "classic.table_data" {
        tableBar.filtering.addCommands(to: menu)
        tableBar.addSizes(to: menu.group("browse.size"))
      }
    }
    if onHeader && active && source == "classic.table_data" { addClearTableSort(to: menu) }
    menu.entry("menu.stickyTab", "plus.square.on.square", available) { [weak ws] in
      ws?.openTable(shape)
    }
    menu.divide()
    menu.entry("structure.open", "tablecells", available) { [weak ws] in
      ws?.presentStructure(shape)
    }
    menu.entry("structure.copy", "doc.on.doc", available) { [weak ws] in ws?.copyDefinition() }
    let request = requestNumber
    let generation = ws.refreshID
    menu.requireTarget { [weak self, weak ws] in
      guard let self, let ws, ws.current === self, ws.owner?.active === ws,
        SQL.sameName(ws.shape?.target, shape.target), ws.refreshID == generation,
        !self.pendingStart, !self.running, !self.pageLoading, self.requestNumber == request,
        self.window?.attachedSheet == nil
      else { return false }
      return true
    }
  }
}
