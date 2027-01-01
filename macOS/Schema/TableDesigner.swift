import AppKit

final class TableDesigner: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSComboBoxDelegate
{
  let database: String, lite: Bool
  let panel = ToolPanel(
    contentRect: NSRect(x: 0, y: 0, width: 960, height: 570), styleMask: [.titled, .resizable],
    backing: .buffered, defer: false)
  let body = Panel(Design.canvas), grid = DesignerTable(), preview = SQLPreview()
  let tableName = field(), heading = label(L("ui.table"), InterfaceType.panelTitle, .semibold),
    target = label("", 12, .medium)
  let count = label("", 12, .semibold), status = label("", 12)
  let grip = PreviewGrip()
  var sqlHeight: CGFloat?
  var collapsed = false
  lazy var sqlTitle = Button(L("index.preview"), "chevron.down") { [weak self] in
    guard let self else { return }
    self.collapsed.toggle()
    self.layout()
  }
  lazy var copyPreview = Button(icon: "doc.on.doc", tip: L("ctx.copySQL")) { [weak self] in
    guard let self, let prepared, self.preview.string.utf8.elementsEqual(prepared.sql.utf8) else { return }
    clipboard(prepared.sql)
  }
  lazy var rows = scrollPane(grid)
  lazy var sqlPane = scrollPane(preview, horizontal: false)
  lazy var add = Button(L("ui.add_column"), "plus") { [weak self] in self?.addField() }
  lazy var duplicate = Button(L("design.duplicate"), "plus.square.on.square") { [weak self] in
    self?.duplicateField()
  }
  lazy var paste = Button(L("design.paste"), "doc.on.clipboard", tip: L("design.pasteTip")) {
    [weak self] in
    guard let names = NSPasteboard.general.string(forType: .string) else {
      NSSound.beep()
      return
    }
    self?.pasteNames(names)
  }
  lazy var remove = Button(L("design.remove"), "minus") { [weak self] in self?.removeField() }
  lazy var up = Button(icon: "arrow.up", tip: L("index.up")) { [weak self] in self?.move(-1) }
  lazy var down = Button(icon: "arrow.down", tip: L("index.down")) { [weak self] in self?.move(1) }
  lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(dismiss))
  lazy var apply = NSButton(title: L("database.create"), target: self, action: #selector(accept))
  var fields = [
    ColumnDraft(name: "id", type: "INTEGER", primary: true, automatic: true),
    ColumnDraft(name: "", type: "VARCHAR(255)"),
  ]
  var destination: TableTarget?
  var keys = TableKeys()
  var prepared: TableChange?
  var editingIndex: IndexDesigner?
  var editingRelation: ForeignKeyEditor?
  let keyGrid = PreviewGrid()
  lazy var addKey = Button(L("structure.new"), "plus") { [weak self] in self?.editKey() }
  lazy var updateKey = Button(L("structure.modify"), "pencil") { [weak self] in self?.editSelectedKey() }
  lazy var removeKey = Button(L("design.remove"), "minus") { [weak self] in self?.removeSelectedKey() }
  let triggerHint = label(L("design.triggerAfterCreate"), InterfaceType.body)
  var activeSection: Int { tabs.selectedSegment }
  let options = TableOptionControls(), reader = OptionReader()
  lazy var tabs = TableSections.control(options: !lite)
  var tableNote: NSTextField { options.comment }
  let noteLabel = label(L("options.comment"), InterfaceType.panelTitle, .semibold)
  var editing: ColumnDraft?
  var invalidField: UUID?
  var invalidProperty = Property.name
  lazy var locateError = Button(icon: "scope", tip: L("design.locate")) { [weak self] in
    guard let self, let index = self.fields.firstIndex(where: { $0.id == self.invalidField }) else { return }
    if self.activeSection != 0 { self.tabs.selectedSegment = 0; self.chooseSection() }
    self.focusField(index, self.invalidProperty)
  }
  lazy var advanced = Button(L("design.advanced"), "slider.horizontal.3") { [weak self] in self?.toggleAdvanced() }
  lazy var retry = Button(L("options.retry"), "arrow.clockwise") { [weak self] in
    if let self, let workspace = self.workspace { self.loadOptions(workspace) }
  }
  weak var workspace: Workspace?
  var optionError: String?
  var storageVisible: Bool { !lite && activeSection == TableSections.optionsPage }
  init(database: String, lite: Bool) {
    self.database = database
    self.lite = lite
    super.init()
    let initial = fields
    panel.draftSQL = { [weak self] in (try? self?.creation().sql) ?? "" }
    panel.closeForm = { [weak self] in
      guard let self else { return .clean }
      let options = lite ? TableOptions() : self.options.value
      let nested = ToolCloseState.editor(index: editingIndex, foreign: editingRelation)
      guard !tableName.stringValue.isEmpty || fields != initial || !keys.isEmpty
        || options != TableOptions() || nested != nil else { return .clean }
      return .design(tableName.stringValue, fields, keys, options, nested)
    }
    panel.unfinishedDraft = { [weak self] in
      guard let self else { return false }
      if self.editingIndex != nil || self.editingRelation != nil { return true }
      return self.panel.closeForm?() != .clean && (try? self.creation()) == nil
    }
    panel.isReleasedWhenClosed = false
    panel.title = L("menu.designer")
    panel.contentMinSize = NSSize(width: 840, height: 494)
    panel.toolContent = body
    target.stringValue = (lite ? "SQLite" : "MySQL / MariaDB") + " · " + database
    target.textColor = Design.muted
    target.alignment = .right
    tableName.delegate = self
    tableName.setAccessibilityLabel(heading.stringValue)
    grid.configureFieldGrid()
    buildFields()
    grid.delegate = self
    grid.dataSource = self
    rows.borderType = .bezelBorder
    sqlPane.borderType = .bezelBorder
    // 首次滚动前启用高亮使用的 TextKit 1，避免切换布局引擎时遗留待执行的滚动回调。
    _ = preview.layoutManager
    preview.isRichText = false
    preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    preview.textContainerInset = NSSize(width: 9, height: 6)
    preview.autoresizingMask = [.width]
    preview.backgroundColor = Design.canvas
    preview.setAccessibilityLabel(L("index.preview"))
    grip.setAccessibilityLabel(L("design.previewResize"))
    grip.resize = { [weak self] delta in
      guard let self else { return }
      self.sqlHeight = self.sqlPane.frame.height + delta
      self.layout()
    }
    cancel.useLocalKey("\u{1b}")
    apply.useLocalKey("\r", .command)
    apply.bezelColor = Design.primary
    body.add(
      tableName, heading, target, count, add, duplicate, paste, remove, up, down, rows, sqlTitle,
      sqlPane, status, cancel, apply, grip, copyPreview, locateError)
    locateError.isHidden = true
    tabs.selectedSegment = 0
    tabs.target = self
    tabs.action = #selector(chooseSection)
    triggerHint.textColor = Design.muted
    triggerHint.alignment = .center
    keyGrid.table.target = self
    keyGrid.table.action = #selector(updateKeySelection)
    keyGrid.table.doubleAction = #selector(editSelectedKey)
    keyGrid.table.allowsMultipleSelection = false
    keyGrid.table.applyResultFont(minimum: 26)
    keyGrid.table.style = .plain
    body.add(tabs, addKey, updateKey, removeKey, keyGrid.boxView, triggerHint)
    for view: NSView in [addKey, updateKey, removeKey, keyGrid.boxView, triggerHint] {
      view.isHidden = true
    }
    if !lite {
      panel.contentMinSize = NSSize(width: 876, height: 565)
      panel.setContentSize(NSSize(width: 986, height: 628))
      options.changed = { [weak self] in self?.refresh() }
      options.separateComment()
      tableNote.delegate = self
      advanced.toolTip = L("design.extraTitle")
      body.add(options.header, options.body, noteLabel, tableNote, advanced, retry)
      options.header.isHidden = true
      options.body.isHidden = true
      retry.isHidden = true
      target.stringValue = database
      target.toolTip = database
    }
    body.onResize = { [weak self] in self?.layout() }
    layout()
    reload(1)
  }
  func layout() {
    let layout = TableDesignLayout(body)
    layout.header(heading, name: tableName, noteLabel: noteLabel, note: tableNote,
                  target: target, tabs: tabs, count: count, retry: lite ? nil : retry)
    layout.toolbar([add, duplicate, paste, remove, up, down, addKey, updateKey, removeKey],
                   advanced: lite ? nil : advanced)
    let wide = activeSection == 4
    sqlTitle.isEnabled = !wide
    let bottom = layout.preview(sqlPane, title: sqlTitle, grip: grip, copy: copyPreview,
                                collapsed: collapsed, preferred: sqlHeight, wide: wide, storage: storageVisible)
    if !wide {
      let frame = layout.gridFrame(bottom: bottom)
      rows.frame = frame
      fitFieldColumns()
      keyGrid.boxView.frame = frame
      triggerHint.box(24, frame.midY - 12, layout.width - 48, 24)
    }
    if !lite {
      options.header.box(0, layout.height - 153, layout.width, 63)
      if storageVisible { options.body.box(0, bottom, layout.width, layout.height - bottom - 156) }
    }
    layout.footer([(cancel, 96), (apply, activeSection == 3 ? 234 : 110)], status: status, locate: locateError)
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int { fields.count }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let column else { return nil }
    return fieldCell(column, row: row)
  }
  func tableViewSelectionDidChange(_ notification: Notification) { buttons() }
  func buttons() {
    let n = grid.selectedRow
    duplicate.isEnabled = fields.indices.contains(n)
    remove.isEnabled = duplicate.isEnabled && fields.count > 1
    up.isEnabled = n > 0
    down.isEnabled = duplicate.isEnabled && n + 1 < fields.count
  }
  func select(_ i: Int) {
    guard fields.indices.contains(i), grid.selectedRow != i else { return }
    grid.selectRowIndexes([i], byExtendingSelection: false)
  }
  func refreshAfterTyping() {
    copyPreview.isEnabled = false
    guard fields.count >= 64 else { refresh(); return }
    prepared = nil
    apply.isEnabled = false
    preview.deferRefresh { [weak self] in self?.refresh() }
  }
  func reload(_ i: Int) {
    grid.reloadData()
    select(i)
    grid.scrollRowToVisible(i)
    refresh()
  }
  func insert(_ drafts: [ColumnDraft], focus: Bool = false) {
    guard !drafts.isEmpty, panel.focus(nil) || body.window == nil else { return }
    let i = grid.selectedRow < 0 ? fields.count : grid.selectedRow + 1
    fields.insert(contentsOf: drafts, at: i)
    reload(i + drafts.count - 1)
    if focus { focusField(i, .name) }
  }
  func pasteNames(_ text: String) {
    let names = text.split(whereSeparator: { $0.isNewline || $0 == "\t" }).map {
      $0.trimmingCharacters(in: .whitespaces)
    }.filter { !$0.isEmpty }
    insert(names.map { ColumnDraft(name: $0, type: "VARCHAR(255)") })
  }
  func addField() {
    guard activeSection == 0, !panel.submitting, !panel.showingReceipt else { return }
    if fields.last?.blank != true {
      fields.append(ColumnDraft(name: "", type: "VARCHAR(255)"))
      grid.noteNumberOfRowsChanged()
    }
    focusField(fields.count - 1, .name)
  }
  func duplicateField() {
    let i = grid.selectedRow
    guard fields.indices.contains(i) else { return }
    var c = fields[i]
    c.id = UUID()
    let base = c.name + "_copy"
    c.name = base
    let taken = Set(fields.map { $0.name.lowercased() })
    var index = 2
    while taken.contains(c.name.lowercased()) {
      c.name = base + String(index)
      index += 1
    }
    c.automatic = false
    c.primary = false
    insert([c], focus: true)
  }
  func removeField() {
    let i = grid.selectedRow
    guard fields.indices.contains(i), fields.count > 1 else { return }
    guard !keys.references(fields[i].id) else {
      showError(L("design.keyInUse"))
      return
    }
    fields.remove(at: i)
    reload(min(i, fields.count - 1))
  }
  func move(_ by: Int) {
    let i = grid.selectedRow
    guard fields.indices.contains(i), fields.indices.contains(i + by) else { return }
    fields.swapAt(i, i + by)
    reload(i + by)
  }
  var activeFields: [ColumnDraft] {
    fields.compactMap { c -> ColumnDraft? in
      var item = c
      item.name = c.name.trimmingCharacters(in: .whitespaces)
      if item.blank { return nil }
      return item
    }
  }
  private func creation(columns: [ColumnDraft]? = nil) throws -> TableChange {
    let name = tableName.stringValue.trimmingCharacters(in: .whitespaces)
    let shape = TableShape(database: database, table: name, lite: lite, view: false)
    return try TableChange.create(shape, columns: columns ?? activeFields, options: options.value,
                                  server: options.server, keys: keys)
  }

  func refresh() {
    preview.cancelRefresh()
    let previousError = invalidField
    invalidField = nil
    defer {
      copyPreview.isEnabled = prepared != nil
      if invalidField != previousError {
        locateError.isHidden = invalidField == nil
        layout()
        for id in [previousError, invalidField].compactMap({ $0 }) {
          guard let row = fields.firstIndex(where: { $0.id == id }),
            let cell = grid.view(atColumn: 0, row: row, makeIfNecessary: false) as? InlineFieldCell else { continue }
          cell.textField?.textColor = id == invalidField ? .systemRed : Design.muted
        }
      }
    }
    let active = activeFields
    count.stringValue = L("design.count", ["n": String(active.count)])
    if !lite { options.updateAuto(active.contains(where: \.automatic)) }
    buttons()
    let name = tableName.stringValue.trimmingCharacters(in: .whitespaces)
    do {
      let change = try creation(columns: active)
      prepared = change
      preview.showSQL(change.sql, lite: lite)
      if storageVisible {
        preview.scrollRangeToVisible(NSRange(location: change.sql.utf16.count, length: 0))
      } else if activeSection == 0, fields.indices.contains(grid.selectedRow) {
        let name = fields[grid.selectedRow].name.trimmingCharacters(in: .whitespaces)
        let range = (change.sql as NSString).range(of: SQL.ident(name) + " ", options: .literal)
        if range.location != NSNotFound { preview.scrollRangeToVisible(range) }
      }
      apply.isEnabled = true
      status.stringValue = L("design.typeHelp")
      status.textColor = Design.muted
    } catch {
      prepared = nil
      preview.showSQL("", lite: lite)
      apply.isEnabled = false
      status.textColor = name.isEmpty ? Design.muted : .systemRed
      status.stringValue = name.isEmpty ? L("design.missingTable") : error.localizedDescription
      if !name.isEmpty {
        var names = Set<String>()
        let primary = keys.primaryIDs(active)
        for field in active {
          let badName = !StoredObject.valid(field.name) || !names.insert(field.name.lowercased()).inserted
            || (!lite && field.name.unicodeScalars.count > 64)
          if badName || (try? field.definition(primaryIDs: primary, lite: lite, server: options.server, keys: keys)) == nil {
            invalidField = field.id
            if badName { invalidProperty = .name }
            else if !ColumnDraft.validType(field.type) { invalidProperty = fieldEnabled(.length, field) ? .length : .type }
            else if field.comment.unicodeScalars.count > 1024 || (try? ColumnDraft.literal(field.comment, lite: lite)) == nil {
              invalidProperty = .note
            } else if !field.value.isEmpty && !field.automatic { invalidProperty = .value }
            else { invalidProperty = .type }
            if let row = fields.firstIndex(where: { $0.id == field.id }) {
              status.stringValue = L("design.atRow", ["row": String(row + 1), "error": status.stringValue])
            }
            break
          }
        }
      }
    }
    if let optionError, prepared != nil {
      status.stringValue = optionError
      status.textColor = .systemOrange
    } else if storageVisible, apply.isEnabled {
      status.stringValue = L("options.inheritHint")
    }
    status.toolTip = status.stringValue
  }
  @objc func accept() {
    guard !panel.submitting, !panel.showingReceipt, editingIndex == nil, editingRelation == nil,
      let destination, panel.focus(nil) else { return }
    refresh()
    guard apply.isEnabled, let change = prepared else { return }
    let triggers = activeSection == 3
    destination.submit(change, panel: panel, completed: { [weak self] in
      guard let self else { return }
      let resume = self.panel.surface == nil || destination.workspace?.activeTool === self.panel
      self.panel.finishTool(.OK)
      if triggers && resume && destination.matches {
        destination.workspace?.presentStructure(change.shape, 3)
      }
    }, rejected: { [weak self] error in self?.showError(error) })
  }
  func showError(_ error: String) {
    status.stringValue = error
    status.toolTip = error
    status.textColor = .systemRed
    panel.focus(tableName)
  }
  @objc func dismiss() {
    if editingIndex != nil || editingRelation != nil { finishKeyEditor(); return }
    panel.finishTool()
  }
}

extension TableDesigner {
  func loadOptions(_ ws: Workspace) {
    guard !lite else { return }
    workspace = ws
    optionError = nil
    retry.isHidden = true
    target.stringValue = L("options.loading")
    layout()
    reader.load(ws) { [weak self] result in
      guard let self, self.panel.presented else { return }
      do {
        let (server, _) = try result.get()
        self.installOptions(server)
      } catch {
        self.optionError = L("options.missing") + " " + error.localizedDescription
        self.retry.isHidden = false
        self.target.stringValue = self.database
        self.layout()
        self.refresh()
      }
    }
  }
  func installOptions(_ server: MySQLCatalog) {
    let note = tableNote.stringValue
    options.configure(server)
    tableNote.stringValue = note
    tableNote.isEnabled = true
    if editing == nil { grid.reloadData() }
    target.stringValue = database
    target.toolTip = database + " · " + L("options.live", [
      "n": String(server.charsets.count),
      "m": String(server.collations.values.reduce(0) { $0 + $1.count }),
    ])
    optionError = nil
    retry.isHidden = true
    refresh()
  }

  @objc func chooseSection() {
    panel.focus(nil)
    for v: NSView in [count, add, duplicate, paste, remove, up, down, rows, advanced] {
      v.isHidden = activeSection != 0
    }
    if activeSection == 0 { grid.reloadData() }
    options.header.isHidden = !storageVisible
    options.body.isHidden = !storageVisible
    triggerHint.isHidden = activeSection != 3
    apply.title = L(activeSection == 3 ? "design.createAndOpen" : "database.create")
    if panel.surface == nil { apply.refreshLocalHint() }
    else { panel.refreshSaveHint() }
    let list = activeSection == 1 || activeSection == 2
    for v: NSView in [addKey, updateKey, removeKey, keyGrid.boxView] { v.isHidden = !list }
    if list { reloadKeys() }
    layout()
    refresh()
  }
}
