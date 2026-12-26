import AppKit

/// Metadata, edits and copy actions stay bound to the original table.
struct TableShape {
  let database: String, table: String, lite: Bool, view: Bool
  var target: String { SQL.qualified(database, table) }
  static func sqliteFields(table: String, raw: Bool = false, definitions: Bool = false) -> String {
    let name = SQL.literal(table, lite: true)
    // An ordinary rowid table can have a nullable, non-integer primary key.
    // The INTEGER PRIMARY KEY alias has no separate primary-key index.
    let nullable =
      raw
      ? "x.`notnull`"
      : """
      CASE WHEN x.`notnull` OR (x.pk=1 AND UPPER(x.type)='INTEGER'
        AND NOT EXISTS (SELECT 1 FROM pragma_index_list(\(name)) WHERE origin='pk'))
        THEN 'NO' ELSE 'YES' END
      """
    let include = definitions ? ",s.sql" : ""
    let source =
      definitions
      ? " LEFT JOIN sqlite_schema s ON x.cid=0 AND s.name=\(name) AND s.type='table'" : ""
    return """
      SELECT x.name,x.type,\(nullable),CASE WHEN x.pk>0 THEN 'PRI' ELSE '' END AS key_type,x.dflt_value,
        CASE x.hidden WHEN 2 THEN 'VIRTUAL GENERATED' WHEN 3 THEN 'STORED GENERATED' ELSE '' END AS extra\(include)
      FROM pragma_table_xinfo(\(name)) x\(source) WHERE x.hidden<>1 ORDER BY x.cid
      """
  }
  func query(_ page: Int) -> String {
    let name = SQL.literal(table, lite: lite)
    let db = SQL.literal(database, lite: lite)
    switch page {
    case 0:
      return lite
        ? Self.sqliteFields(table: table)
        : "SHOW FULL COLUMNS FROM " + target
    case 1:
      return lite
        ? "SELECT i.name, i.`unique`, c.seqno, c.name, i.origin, i.partial FROM pragma_index_list(\(name)) AS i LEFT JOIN pragma_index_info(i.name) AS c ORDER BY i.seq,c.seqno"
        : "SHOW INDEX FROM " + target
    case 2:
      return lite
        ? "SELECT * FROM pragma_foreign_key_list(\(name))"
        : "SELECT CONSTRAINT_NAME,COLUMN_NAME,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=\(db) AND TABLE_NAME=\(name) AND REFERENCED_TABLE_NAME IS NOT NULL"
    case 3:
      return lite
        ? "SELECT name, sql FROM sqlite_schema WHERE type='trigger' AND tbl_name=\(name)"
        : "SELECT TRIGGER_NAME,ACTION_TIMING,EVENT_MANIPULATION,ACTION_STATEMENT FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA=\(db) AND EVENT_OBJECT_TABLE=\(name)"
    default:
      return lite
        ? "SELECT sql, sqlite_version() FROM main.sqlite_schema WHERE type='\(view ? "view" : "table")' AND name=\(name)"
        : (view ? "SHOW CREATE VIEW " : "SHOW CREATE TABLE ") + target
    }
  }
  func definition(_ data: Object) throws -> String {
    let i = lite ? 0 : 1
    guard !data.flag("truncated"), data.rows.count == 1, let row = data.rows.first,
      row.indices.contains(i),
      let sql = row[i] as? String,
      lite || SQL.sameName(row[0] as? String, table),
      sql.range(
        of: view
          ? #"(?i)\A\s*CREATE\s+(?:VIEW\s|ALGORITHM\s*=|DEFINER\s*=|SQL\s+SECURITY\s)"#
          : #"(?i)\A\s*CREATE\s+(?:(?:VIRTUAL|TEMPORARY)\s+)?TABLE\s"#, options: .regularExpression)
        != nil
    else { throw PierError(L("structure.fail")) }
    return sql.hasSuffix(";") ? sql : sql + ";"
  }
  func columnDefinition(_ name: String, ddl: String) -> String? {
    MySQLColumn.definitions(ddl)[Data(name.utf8)]
  }
  func rename(_ original: String, to next: String, index: Bool = false) -> String {
    "ALTER TABLE " + target + (index ? " RENAME INDEX " : " RENAME COLUMN ") + SQL.ident(original)
      + " TO " + SQL.ident(next) + ";"
  }
  func dropIndex(_ name: String) -> String {
    lite
      ? "DROP INDEX " + SQL.qualified(database, name) + ";"
      : "ALTER TABLE " + target + " DROP INDEX " + SQL.ident(name) + ";"
  }
}

extension Workspace {
  var tableNode: Node? {
    var node = selected
    if node == nil, tree.selectedRow >= 0, var item = tree.item(atRow: tree.selectedRow) as? Node {
      if item.kind == "pending" { return nil }
      while let parent = tree.parent(forItem: item) as? Node {
        if ["table", "view"].contains(parent.kind) {
          node = parent
          break
        }
        item = parent
      }
    }
    if node == nil, let tab = current, SQL.sameName(tab.dbName, database), !tab.tableName.isEmpty {
      node = nodes.prefix(2).lazy.flatMap(\.children).first {
        SQL.sameName($0.title, tab.tableName) && ["table", "view"].contains($0.kind)
      }
      if node == nil, directory != nil, let pinned = tab.catalogObject,
        SQL.sameName(pinned.title, tab.tableName), ["table", "view"].contains(pinned.kind)
      {
        node = pinned
      }
    }
    return node
  }
  var shape: TableShape? {
    guard let node = tableNode else { return nil }
    return TableShape(
      database: database, table: node.title, lite: profile.lite, view: node.kind == "view")
  }
  func showStructure(_ page: Int = 0, adding: Bool = false, preselect: String? = nil) {
    guard let shape else {
      notice(L("ui.select_a_table_or_view"))
      return
    }
    presentStructure(shape, page, adding: adding, preselect: preselect)
  }
  func presentStructure(
    _ shape: TableShape, _ page: Int = 0, adding: Bool = false, preselect: String? = nil,
    renameColumn: Bool = false
  ) {
    guard SQL.sameName(database, shape.database), owner?.active === self, let window,
      window.attachedSheet == nil
    else { return }
    guard let owner, let tab = current else { return }
    if let existing = owner.toolsOpen.first(where: {
      guard $0.source === tab, let other = $0.controller as? Structure else { return false }
      return other.shape.view == shape.view && other.shape.lite == shape.lite
        && SQL.sameName(other.shape.target, shape.target)
    }), let inspector = existing.controller as? Structure {
      if activeTool !== existing { existing.displayTool() }
      if inspector.page == page && !adding && preselect == nil && !renameColumn,
        inspector.fresh && (inspector.ready || inspector.reading) { return }
      if existing.toolContent === inspector.root, !existing.submitting, !inspector.hasInlineChanges,
        inspector.draftCheck == nil {
        guard inspector.mayLeaveColumns() else { return }
        let section = page == 5 && !inspector.hasOptions ? 0 : page
        inspector.addWhenReady = adding
        inspector.preselect = preselect
        inspector.renameWhenReady = renameColumn && section == 0 ? preselect : nil
        inspector.segment.selectedSegment = section
        inspector.page = section
        inspector.loadSection()
      }
      return
    }
    let panel = Structure(self, shape, page)
    panel.addWhenReady = adding
    panel.preselect = preselect
    panel.renameWhenReady = renameColumn && page == 0 ? preselect : nil
    inspector = panel
    panel.panel.workTitle = shape.table + " · " + L("structure.open")
    // 只读请求与工作页挂载并行，编辑页仍需等工具获得焦点后才能初始化。
    if page == 4 { panel.loadSection() }
    panel.panel.present(in: owner, for: tab, retaining: panel, page: .structure, cancel: { [weak panel] in
      panel?.dismiss()
    }) { [weak self, weak panel] _ in
      if self?.inspector === panel { self?.inspector = nil }
    }
    if page != 4 { panel.loadSection() }
  }
  func copyDefinition(browser: Bool = false) {
    guard let shape = browser ? browserShape : self.shape else {
      notice(L("ui.select_a_table_or_view"))
      return
    }
    hint.stringValue = L("structure.read", ["name": shape.table])
    copyID += 1
    let token = copyID
    let pasteboard = NSPasteboard.general.changeCount
    let origin = current
    let refresh = refreshID
    let revision = profile.num("revision")
    let view =
      shape.view
      ? StoredObject(kind: .view, database: shape.database, name: shape.table, lite: shape.lite)
      : nil
    readSchema(view?.readSQL ?? shape.query(4)) { [weak self] result in
      guard let self, self.copyID == token, self.owner?.active === self else { return }
      let currentShape = browser ? self.browserShape : self.shape
      guard self.current === origin, SQL.sameName(currentShape?.target, shape.target),
        currentShape?.view == shape.view, refresh == self.refreshID,
        self.profile.num("revision") == revision, self.window?.attachedSheet == nil,
        pasteboard == NSPasteboard.general.changeCount
      else {
        self.hint.stringValue = L("structure.changed")
        return
      }
      do {
        let response = try result.get() as? Object ?? [:]
        let text: String
        if let view {
          text = try view.editorSource(view.source(response).text)
        } else {
          text = try shape.definition(response)
        }
        clipboard(text)
        self.hint.stringValue = L("structure.copyok", ["name": shape.table])
      } catch {
        self.hint.stringValue = L("structure.fail")
        notice(L("structure.fail"), error.localizedDescription)
      }
    }
  }
}

final class Structure: NSObject, NSTextFieldDelegate {
  weak var workspace: Workspace?
  let shape: TableShape
  let destination: TableTarget
  var attached: Bool {
    guard let workspace else { return false }
    return workspace.inspector === self || (panel.host != nil && panel.host === workspace.owner)
  }
  let panel = ToolPanel(
    contentRect: NSRect(x: 0, y: 0, width: 896, height: 552), styleMask: [.titled, .resizable],
    backing: .buffered, defer: true)
  let root = Panel(Design.canvas), text = SQLPreview()
  private var grids = [Int: PreviewGrid]()
  var grid: PreviewGrid {
    let section = page < 4 ? page : gridPage ?? 0
    if let existing = grids[section] { return existing }
    let grid = PreviewGrid()
    grids[section] = grid
    grid.table.structure = self
    grid.table.target = self
    grid.table.doubleAction = #selector(doubleClick)
    grid.table.style = .plain
    grid.table.intercellSpacing = NSSize(width: 3, height: 2)
    grid.table.applyResultFont(minimum: 26)
    grid.table.usesAlternatingRowBackgroundColors = true
    grid.table.setAccessibilityLabel(L("structure.open"))
    grid.boxView.isHidden = page >= 4
    if sqlBox.superview === root { root.addSubview(grid.boxView, positioned: .below, relativeTo: sqlBox) }
    return grid
  }
  var inlineSQLValid = false
  let tableNote = field("", L("options.commentHint")), noteLabel = label(L("options.comment"), 12, .medium)
  var originalComment: String?
  lazy var locateError = Button("", "scope", tip: L("design.locate")) { [weak self] in
    guard let self, self.draftCheck == nil, let batch = self.inlineColumns else { return }
    if let id = batch.invalidRow, let line = batch.order.firstIndex(of: id) {
      self.beginInline(line, batch.invalidProperty)
    } else if self.tableNote.isEnabled { self.panel.focus(self.tableNote) }
  }
  let grip = PreviewGrip(), fieldReader = OptionReader()
  var sqlHeight: CGFloat?
  lazy var advanced = Button(L("design.advanced"), "slider.horizontal.3") { [weak self] in self?.toggleAdvanced() }
  lazy var copyPreview = Button("", "doc.on.doc", tip: L("ctx.copySQL")) { [weak self] in
    guard let self, self.inlineSQLValid, !self.text.string.isEmpty else { return }
    clipboard(self.text.string)
  }
  lazy var sqlBox = scrollPane(text, horizontal: false)
  let title = label("", InterfaceType.panelTitle, .semibold),
    subtitle = label("", InterfaceType.caption), status = label("", 12)
  lazy var segment = TableSections.control(options: hasOptions)
  var page: Int, revision = 0, ddl = "", ready = false, columns = [String]()
  private var ddlTarget: InfoTarget?
  private var ddlRead: UUID?
  private var observed: InfoTarget?
  private var began: TimeInterval = 0
  private var suspended = false
  private var gridPage: Int?
  private var positions = [Int: PreviewGrid.Position]()
  private var selection: NSRange?
  private var textOrigin: NSPoint?
  private var pendingSection = false
  var reading: Bool { pendingSection || ddlRead != nil }
  fileprivate var fresh: Bool {
    guard let ws = workspace, let tab = destination.tab else { return false }
    return observed != nil && observed == currentDDLTarget && SchemaStore.shared.canReuse(in: ws, tab: tab)
      && ProcessInfo.processInfo.systemUptime - began < SchemaStore.lifetime
  }
  fileprivate var currentDDLTarget: InfoTarget? {
    guard let ws = workspace, let tab = destination.tab, tab.workspace === ws,
      !tab.closedSession, !tab.sessionLost, SQL.sameName(tab.dbName, shape.database),
      ws.profile.num("revision") == profileRevision else { return nil }
    return InfoTarget(connection: ws.profile.executionID, revision: profileRevision,
      refresh: ws.refreshID, shape: shape)
  }
  fileprivate var canReuseDDL: Bool {
    guard let ddlTarget, ddlTarget == currentDDLTarget else { return false }
    return ddlRead != nil || (!ddl.isEmpty && workspace?.infoNeedsVerification == false)
  }

  func invalidateDDL() {
    observed = nil
    ddlTarget = nil
    guard page == 4 else { return }
    ddlRead = nil
    ddl = ""
    ready = false
    copySQL.isEnabled = false
    text.showSQL("", lite: shape.lite)
    describe(L("structure.changed"), error: true)
  }
  var addWhenReady = false, preselect: String?
  var columnDetails = Cells()
  var inlineColumns: InlineColumns?
  var sqliteVersion = ""
  var renameWhenReady: String?
  var activeCell: InlineColumnCell?
  lazy var revertColumn = NSButton(
    title: L("inline.revert"), target: self, action: #selector(revertSelectedColumn))
  lazy var revertColumns = NSButton(
    title: L("inline.revertAll"), target: self, action: #selector(revertAllColumns))
  lazy var saveColumns = NSButton(
    title: L("tableChange.saveChanges"), target: self, action: #selector(saveColumnEdits))
  lazy var showColumnSQL = NSButton(title: L("index.preview"), target: self, action: #selector(toggleColumnSQL))
  let profileRevision: Int
  var indexHeaders = [String]()
  var loadingFields = false
  var draftCheck: UUID?
  lazy var moveUp = Button("", "arrow.up", tip: L("structure.moveUp")) { [weak self] in
    self?.moveSelected(-1)
  }
  lazy var moveDown = Button("", "arrow.down", tip: L("structure.moveDown")) { [weak self] in
    self?.moveSelected(1)
  }
  var indexDesigner: IndexDesigner?
  var columnDesigner: ColumnDesigner?
  var foreignEditor: ForeignKeyEditor?
  var tableOptions: AlterTableEditor?
  var hasOptions: Bool { !shape.lite && !shape.view }
  var writable: Bool { !shape.view && workspace?.profile.flag("readonly") == false }
  lazy var add = NSButton(title: L("structure.new"), target: self, action: #selector(addField))
  lazy var rename = NSButton(
    title: L("structure.rename"), target: self, action: #selector(renameField))
  lazy var edit = NSButton(title: L("structure.modify"), target: self, action: #selector(editField))
  lazy var drop = NSButton(title: L("structure.remove"), target: self, action: #selector(dropField))
  lazy var copySQL = NSButton(title: L("structure.copy"), target: self, action: #selector(copyDDL))
  lazy var close = NSButton(title: L("ui.close"), target: self, action: #selector(dismiss))
  lazy var reload = NSButton(
    image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L("ui.refresh"))!,
    target: self, action: #selector(refreshView))
  init(_ ws: Workspace, _ shape: TableShape, _ page: Int) {
    self.workspace = ws
    destination = TableTarget(ws)
    profileRevision = ws.profile.num("revision")
    self.shape = shape
    self.page = page == 5 && (shape.lite || shape.view) ? 0 : page
    super.init()
    panel.title = L("structure.open") + " · " + ws.profile.str("name") + " / " + shape.database
    panel.toolContent = root
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 820, height: 470)
    title.stringValue = shape.table
    title.lineBreakMode = .byTruncatingMiddle
    subtitle.stringValue =
      ws.profile.str("name") + "   /   " + shape.database + " · "
      + (writable ? L("ui.read_write") : L("structure.viewOnly"))
    subtitle.textColor = Design.muted
    segment.target = self
    segment.action = #selector(selectSection)
    if hasOptions {
      panel.contentMinSize = NSSize(width: 864, height: 558)
      panel.setContentSize(NSSize(width: 960, height: 616))
    }
    segment.selectedSegment = self.page
    text.isRichText = false
    text.usesFindBar = true
    text.font = TextRole.sql.font
    text.textContainerInset = NSSize(width: 14, height: 14)
    text.backgroundColor = Design.canvas
    text.autoresizingMask = [.width, .height]
    status.textColor = Design.muted
    status.lineBreakMode = .byTruncatingTail
    status.isSelectable = true
    close.useLocalKey("\u{1b}")
    reload.bezelStyle = .rounded
    reload.setAccessibilityLabel(L("ui.refreshView"))
    Shortcuts.shared.hints.watch(reload, title: L("ui.refreshView"), ids: [Shortcuts.refreshView])
    root.add(title, subtitle, segment, sqlBox, copySQL, close, status, reload)
    saveColumns.isHidden = true
    saveColumns.bezelColor = Design.accent
    saveColumns.useLocalKey("s", .command)
    if self.page != 4 { installMetadataControls() }
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }

  // 直达 DDL 时不创建字段网格、编辑按钮和草稿预览控件。
  private func installMetadataControls() {
    guard saveColumns.superview == nil else { return }
    tableNote.delegate = self
    tableNote.isEnabled = false
    tableNote.setAccessibilityLabel(L("options.comment"))
    advanced.toolTip = L("design.extraTitle")
    moveUp.toolTip = L("structure.moveUp") + " · " + L("design.staged")
    moveDown.toolTip = L("structure.moveDown") + " · " + L("design.staged")
    grip.setAccessibilityLabel(L("design.previewResize"))
    grip.resize = { [weak self] delta in
      guard let self else { return }
      self.sqlHeight = self.sqlBox.frame.height + delta
      self.layout()
    }
    root.add(grip, tableNote, noteLabel, advanced, locateError)
    locateError.isHidden = true
    root.add(add, rename, edit, drop, moveUp, moveDown, revertColumn, revertColumns,
      saveColumns, showColumnSQL, copyPreview)
    for button in [revertColumn, revertColumns, showColumnSQL] { button.isHidden = true }
  }
  func layout() {
    guard !suspended else { return }
    let w = root.bounds.width
    let h = root.bounds.height
    let width = TableSections.width(options: hasOptions)
    title.box(20, h - 34, w - width - 80, 23)
    subtitle.box(20, h - 54, w - width - 78, 18)
    title.toolTip = title.stringValue
    subtitle.toolTip = subtitle.stringValue
    segment.box(w - width - 58, h - 46, width, 31)
    reload.box(w - 52, h - 47, 38, 32)
    status.box(20, 53, w - 72, 20)
    if saveColumns.superview == nil {
      sqlBox.box(0, 83, w, max(0, h - 150))
      text.frame.size.width = sqlBox.contentSize.width
      DialogActions(width: w, centerY: 27).trailing([(copySQL, 206), (close, 106)])
      return
    }
    let fieldsVisible = hasOptions && page == 0
    for view: NSView in [noteLabel, tableNote, advanced] { view.isHidden = !fieldsVisible }
    if fieldsVisible {
      let left = DialogActions.inset
      let labelHeight = ceil(noteLabel.intrinsicContentSize.height)
      noteLabel.box(left, h - 80 - labelHeight / 2, ceil(noteLabel.intrinsicContentSize.width) + 6, labelHeight)
      advanced.box(w - left - advanced.intrinsicContentSize.width, h - 94, advanced.intrinsicContentSize.width, 28)
      let x = noteLabel.frame.maxX + DialogActions.gap
      tableNote.box(x, h - 94, advanced.frame.minX - x - DialogActions.gap, 28)
    }
    let height = max(0, h - (fieldsVisible ? 188 : 150))
    let split = page == 0 && !sqlBox.isHidden && hasInlineChanges
    let previewHeight = split ? min(max(64, sqlHeight ?? floor(height * 0.32)), max(64, height - 134)) : 0
    let offset = split ? previewHeight + DialogActions.gap : 0
    grip.isHidden = !split
    grip.box(0, 83 + previewHeight, w, DialogActions.gap)
    copyPreview.isHidden = !split
    copyPreview.box(w - 42, 83 + previewHeight - 30, 28, 28)
    text.textContainerInset = NSSize(width: split ? 38 : 14, height: 14)
    grid.boxView.box(0, 83 + offset, w, max(0, height - offset))
    sqlBox.box(0, 83, w, split ? previewHeight : height)
    text.frame.size.width = sqlBox.contentSize.width
    tableOptions?.area.frame = grid.boxView.frame
    locateError.box(w - 44, 49, 28, 28)
    layoutActions()
  }

  func layoutActions() {
    panel.refreshSaveHint()
    let w = root.bounds.width
    let row = DialogActions(width: w, centerY: 27)
    let editing: [(NSButton, CGFloat)] = [(add, page == 3 ? 142 : 91), (rename, 107), (drop, 94), (edit, 135)]
    let end = row.leading(editing.filter { !$0.0.isHidden })
    moveUp.box(end + DialogActions.gap, 13, 28, 28)
    moveDown.box(moveUp.frame.maxX + DialogActions.iconGap, 13, 28, 28)
    let undoEnd = row.leading([(revertColumn, 130), (revertColumns, 116)])
    if !revertColumns.isHidden {
      moveUp.box(undoEnd + DialogActions.gap, 13, 28, 28)
      moveDown.box(moveUp.frame.maxX + DialogActions.iconGap, 13, 28, 28)
    }
    let available = w - DialogActions.inset - 106 - DialogActions.gap
    let occupied = moveDown.isHidden ? end : moveDown.frame.maxX
    let copyWidth = min(206, available - occupied - DialogActions.gap)
    row.trailing([(copySQL, copyWidth), (close, 106)])
    if !saveColumns.isHidden {
      row.trailing([(showColumnSQL, 133), (saveColumns, 146), (close, 98)])
    }
  }
  @objc func dismiss() {
    guard !panel.submitting else { return }
    if panel.toolContent !== root { finishEditor(nil); return }
    if hasInlineChanges && draftCheck != nil {
      draftCheck = nil
      selectionChanged()
      describe(L("inline.cancelled"))
      return
    }
    guard mayLeaveColumns(), tableOptions?.canDiscard() != false else { return }
    endEditing()
  }
  func invalidateReads() {
    draftCheck = nil
    ddlRead = nil
    revision += 1
  }
  private func endEditing() {
    invalidateReads()
    panel.finishTool()
  }
  @objc func selectSection() {
    if page == segment.selectedSegment && fresh && (ready || reading) { return }
    guard draftCheck == nil, mayLeaveColumns() else {
      segment.selectedSegment = page
      return
    }
    renameWhenReady = nil
    addWhenReady = false
    preselect = nil
    page = segment.selectedSegment
    loadSection()
  }
  func describe(_ message: String, error: Bool = false) {
    status.stringValue = message
    status.toolTip = message
    status.textColor = error ? .systemRed : Design.muted
  }
  @objc func refresh() {
    guard let ws = workspace, let tab = destination.tab, draftCheck == nil, !panel.submitting,
      !panel.showingReceipt, mayLeaveColumns(), tableOptions?.canDiscard() != false else { return }
    if page == 4 && ready {
      selection = text.selectedRange()
      textOrigin = sqlBox.contentView.bounds.origin
    }
    SchemaStore.shared.invalidate(in: ws, tab: tab, shape: shape)
    ws.expireSchemaViews(shape: shape, source: tab, except: self)
    observed = nil
    tableOptions?.invalidate()
    ddlTarget = nil
    ddlRead = nil
    ddl = ""
    copySQL.isEnabled = false
    columns = []
    columnDetails = []
    loadSection()
  }
  private func showDDL() {
    let server = shape.lite ? sqliteVersion : workspace?.profile.str("serverVersion") ?? ""
    text.showSQL(ddl, lite: shape.lite, version: server, originalDDL: true)
    if let selection, NSMaxRange(selection) <= ddl.utf16.count { text.setSelectedRange(selection) }
    if let textOrigin { sqlBox.contentView.scroll(to: textOrigin) }
    selection = nil
    textOrigin = nil
    copySQL.isEnabled = true
    describe("")
    ready = true
  }
  private func fetchDDL(_ ws: Workspace) {
    guard let target = currentDDLTarget else { invalidateDDL(); return }
    if ddlRead != nil && ddlTarget == target { return }
    let token = UUID()
    ddlRead = token
    ddlTarget = target
    ws.readPart(.ddl, shape: shape, sql: shape.query(4), from: destination, live: tableOptions?.dirty == true,
      valid: { [weak self] in self?.ddlRead == token }) { [weak self] result in
      guard let self, self.ddlRead == token else { return }
      self.ddlRead = nil
      // 用户刷新、切库或写入期间到达的旧定义不能成为新的编辑基线。
      guard self.currentDDLTarget == target, self.ddlTarget == target else {
        self.invalidateDDL()
        if self.page != 4 { self.describe(L("structure.changed"), error: true) }
        return
      }
      do {
        let data = try result.get() as? Object ?? [:]
        self.ddl = try self.shape.definition(data)
        if self.shape.lite {
          self.sqliteVersion = data.rows.first?.dropFirst().first as? String ?? ""
        }
        self.prepareInline()
        self.copySQL.isEnabled = true
        if self.page <= 2 { self.selectionChanged() }
        if self.page == TableSections.optionsPage, let ws = self.workspace { self.tableOptions?.load(ws) }
        if self.page == 4 { self.showDDL() }
      } catch {
        if self.page == 4 || self.page == TableSections.optionsPage {
          if self.page == 4 { self.text.showSQL("", lite: self.shape.lite) }
          self.describe(error.localizedDescription, error: true)
        } else {
          if self.page == 0 { self.tableNote.stringValue = "" }
          self.copySQL.toolTip = error.localizedDescription
        }
      }
    }
  }
  private var rendered = [Int: Object]()
  private var verified = Set<Int>()
  var savedInline: InlineColumns?

  private func savePosition() {
    guard let gridPage, let current = grids[gridPage], rendered[gridPage] != nil else { return }
    let key = gridPage == 1 && !shape.lite
      ? rendered[gridPage]?.columns.firstIndex { $0.lowercased() == "key_name" } ?? 0 : 0
    positions[gridPage] = current.capture(key: key)
  }

  func suspendMetadata() {
    guard !suspended, !panel.submitting, !panel.showingReceipt, panel.toolContent === root,
      draftCheck == nil, !hasInlineChanges, activeCell == nil, tableOptions?.dirty != true,
      !loadingFields, !addWhenReady, renameWhenReady == nil else { return }
    savePosition()
    if page == 4, !text.string.isEmpty {
      selection = text.selectedRange()
      textOrigin = sqlBox.contentView.bounds.origin
    }
    suspended = true
    revision += 1
    ddlRead = nil
    pendingSection = false
    observed = nil
    ddlTarget = nil
    ddl = ""
    copySQL.isEnabled = false
    ready = false
    text.showSQL("", lite: shape.lite)
    for item in grids.values { item.boxView.removeFromSuperview() }
    grids.removeAll()
    rendered.removeAll()
    gridPage = nil
    columns = []
    columnDetails = []
    originalComment = nil
    inlineColumns = nil
    savedInline = nil
  }

  func resumeMetadata() {
    guard suspended else { return }
    loadSection()
  }

  func loadSection() {
    guard let ws = workspace else { return }
    suspended = false
    savePosition()
    if let batch = inlineColumns, !hasInlineChanges { savedInline = batch }
    if !fresh || tableOptions?.dirty == true {
      inlineColumns = nil
      // 只在重读同一分区时保留原内容，不能让旧分区在稍后切回时重新出现。
      for (index, view) in grids where index != page {
        rendered[index] = nil
        view.releaseRows()
      }
      if page != 4 { text.showSQL("", lite: shape.lite) }
      began = ProcessInfo.processInfo.systemUptime
      observed = currentDDLTarget
      if let tab = destination.tab, let stamp = SchemaStore.shared.timestamp(ws.schemaKey(shape, tab: tab)) {
        began = stamp
      }
      verified.removeAll()
      savedInline = nil
      ddlTarget = nil
      ddlRead = nil
      columns = []
      columnDetails = []
      if tableOptions?.dirty == false { tableOptions?.invalidate() }
    }
    revision += 1
    let version = revision
    ready = false
    pendingSection = page < 4
    if page != 4 { installMetadataControls() }
    sqlBox.isHidden = page != 4
    text.cancelRefresh()
    text.setAccessibilityLabel("DDL")
    if page < 4 { gridPage = page }
    for (index, grid) in grids { grid.boxView.isHidden = page != index }
    if saveColumns.superview != nil { resetMetadataControls() }
    layout()
    if !canReuseDDL {
      ddl = ""
      copySQL.isEnabled = false
    }
    describe("")
    if page == 4 {
      if ddl.isEmpty { fetchDDL(ws) } else { showDDL() }
    } else { loadMetadata(ws, version: version) }
    if !ready && reading {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
        guard let self, revision == version, !ready, reading else { return }
        describe(L("structure.read", ["name": shape.table]))
      }
    }
  }

  private func resetMetadataControls() {
    tableOptions?.show(false)
    grid.boxView.isHidden = page >= 4
    loadingFields = false
    draftCheck = nil
    indexHeaders = []
    inlineColumns = nil
    originalComment = nil
    if page != 0 || rendered[0] == nil { tableNote.stringValue = "" }
    tableNote.isEnabled = false
    locateError.isHidden = true
    for button in [revertColumn, revertColumns, saveColumns, showColumnSQL] { button.isHidden = true }
    showColumnSQL.title = L("index.preview")
    copySQL.isHidden = false
    reload.isEnabled = true
    if page < 4 { grid.table.isEnabled = false }
    inlineSQLValid = false
    for control in [add, rename, edit, drop] {
      control.isHidden = !writable || page > 2
      control.isEnabled = false
    }
    edit.isHidden = page == 3 ? false : !writable || page > 1 || shape.lite
    edit.title = L(page == 3 ? "object.show" : page == 1 ? "index.edit" : "structure.modify")
    if page == 3 { add.isHidden = !writable }
    add.title = L(page == 3 ? "object.addTrigger" : "structure.new")
    for button in [moveUp, moveDown] {
      button.isHidden = !writable || shape.lite || page != 0
      button.isEnabled = false
    }
    rename.isHidden = !writable || page > 1 || (page == 1 && shape.lite)
    if page == 2 && shape.lite {
      add.isHidden = true
      drop.isHidden = true
    }
  }

  private func loadMetadata(_ ws: Workspace, version: Int) {
    if page == TableSections.optionsPage && hasOptions {
      if tableOptions == nil { tableOptions = AlterTableEditor(self) }
      layout()
      if ddl.isEmpty { fetchDDL(ws) } else { tableOptions?.load(ws) }
      return
    }
    let section = page
    let apply: SchemaStore.Reply = { [weak self] response in
      guard let self, self.revision == version else { return }
      self.pendingSection = false
      do {
        guard let data = try response.get() as? Object, !data.flag("truncated"), data.str("error").isEmpty,
          !data.columns.isEmpty, let rows = data["rows"] as? Cells,
          rows.allSatisfy({ $0.count == data.columns.count }),
          section != 0 || (!rows.isEmpty && rows.allSatisfy({ $0[0] is String })) else {
          throw PierError(L("structure.fail"))
        }
        let unchanged = self.verified.contains(section) || self.rendered[section].map {
          data.columns.elementsEqual($0.columns, by: SQL.sameName) && SchemaStore.sameRows(rows, $0.rows)
        } == true
        self.verified.insert(section)
        self.rendered[section] = data
        if section == 0 {
          self.columnDetails = rows
          self.columns = rows.compactMap { $0.first as? String }
        }
        if section == 1 { self.indexHeaders = data.columns }
        if !unchanged { self.showMetadata(data) }
        self.grid.table.isEnabled = true
        let fields = self.grid.table.tableColumns.filter { !$0.isHidden }
        let width = fields.reduce(0) { $0 + $1.width + 3 }
        if !fields.isEmpty, width < self.root.bounds.width - 15 {
          let extra = (self.root.bounds.width - 15 - width) / CGFloat(fields.count)
          fields.forEach { $0.width += extra }
        }
        self.ready = true
        self.add.isEnabled = true
        let preferred = self.addWhenReady ? nil : self.preselect
        let row = TableShape.metadataRow(in: data.rows, key: self.metadataKey, preferred: preferred)
        if preferred == nil, !self.addWhenReady, let saved = self.positions[section] {
          self.grid.restore(saved, key: self.metadataKey)
        } else if let row {
          self.grid.table.selectRowIndexes([row], byExtendingSelection: false)
          self.grid.table.scrollRowToVisible(row)
        } else {
          self.grid.table.deselectAll(nil)
        }
        if !self.addWhenReady { self.preselect = nil }
        self.selectionChanged()
        if preferred != nil && row == nil {
          self.describe(L("structure.changed"), error: true)
        } else {
          self.describe(
            data.rows.isEmpty
              ? L("structure.empty") : self.writable ? L("structure.preview") : self.shape.target)
        }
        self.prepareInline()
        if self.addWhenReady && self.writable {
          self.addWhenReady = false
          self.addField()
        }
      } catch {
        self.rendered[section] = nil
        if section == 0 { self.tableNote.stringValue = "" }
        self.grid.releaseRows()
        self.describe(error.localizedDescription, error: true)
      }
    }
    if verified.contains(section), let data = rendered[section] { apply(.success(data)) }
    else {
      ws.readPart(.section(section), shape: shape, sql: shape.query(section), from: destination,
        valid: { [weak self] in self?.revision == version }, apply)
    }
    guard revision == version, ddl.isEmpty else { return }
    if page == 0 || writable && page <= 2 { fetchDDL(ws) }
    else { copySQL.isEnabled = true }
  }
  /// Normalize the presentation of vendor metadata. Selection still addresses
  /// the unmodified SHOW result, including optional columns from different releases.
  func showMetadata(_ result: Object) {
    var data = result
    let titles = result.columns
    let lite = shape.lite
    func yesNo(_ x: String) -> String {
      switch x.uppercased() {
      case "YES", "1": return L("structure.yes")
      case "NO", "0": return L("structure.no")
      default: return x
      }
    }
    if page == 0 && titles.count == (lite ? 6 : 9) {
      let labels =
        lite
        ? [
          "structure.column", "ui.type", "structure.null", "structure.key", "structure.default",
          "structure.extra",
        ]
        : [
          "structure.column", "ui.type", "structure.collation", "structure.null", "structure.key",
          "structure.default", "structure.extra", "structure.privileges", "structure.comment",
        ]
      let expanded = hasOptions && writable
      let extra = ["design.length", "options.unsigned", "design.zero", "design.update", "options.charset",
                   "options.collation", "design.binary"]
      data["columns"] = (labels + (expanded ? extra : [])).map { L($0) }
      if expanded { data["rows"] = result.rows.map(fieldRow) }
      let order = lite ? [0, 1, 3, 2, 4, 5] : expanded
        ? [0, 1, 9, 10, 4, 3, 5, 8, 6, 13, 14, 12, 11, 15, 2, 7] : [0, 1, 4, 3, 5, 8, 6, 2, 7]
      let widths: [CGFloat] = expanded
        ? [126, 110, 65, 72, 67, 80, 110, 135, 130, 128, 178, 94, 66, 70, 183, 196]
        : [152, 142, 85, 92, 92, 147, 122, 195, 245]
      grid.set(data, order: order, widths: widths) { row, i in
        let text = cellText(row[i])
        if i == (lite ? 2 : 3) { return yesNo(text) }
        if i == (lite ? 3 : 4) {
          switch text {
          case "PRI": return L("design.primary")
          case "UNI": return L("design.unique")
          case "MUL": return L("structure.index")
          default: return text
          }
        }
        if i == (lite ? 4 : 5), row[i] is NSNull { return "—" }
        return text
      }
      if hasOptions { applyFieldVisibility() }
      return
    }
    if page == 1 && lite && titles.count == 6 {
      data["columns"] = [
        "structure.index", "structure.unique", "structure.ordinal", "structure.column",
        "structure.origin", "structure.partial",
      ].map { L($0) }
      grid.set(data, order: [0, 1, 2, 3, 4, 5], widths: [220, 110, 84, 166, 98, 120]) { row, i in
        let text = cellText(row[i])
        switch i {
        case 1, 5: return yesNo(text)
        case 2: if let number = Int(text) { return String(number + 1) }
        case 4:
          return ["pk": L("index.primary"), "c": "CREATE INDEX", "u": "UNIQUE"][text] ?? text
        default: break
        }
        return text
      }
      return
    }
    if page == 1 && !lite {
      let keys = titles.map { $0.lowercased() }
      let layout: [(String, String, CGFloat)] = [
        ("key_name", "structure.index", 194), ("non_unique", "structure.method", 105),
        ("seq_in_index", "structure.ordinal", 82), ("column_name", "structure.column", 143),
        ("sub_part", "index.prefix", 83), ("collation", "index.direction", 72),
        ("index_type", "structure.algorithm", 98),
        ("cardinality", "structure.distinct", 104), ("null", "structure.null", 94),
        ("index_comment", "structure.indexComment", 175), ("comment", "structure.comment", 160),
        ("visible", "structure.visibility", 90), ("ignored", "structure.ignored", 85),
        ("expression", "structure.expr", 200), ("packed", "structure.packed", 92),
        ("table", "ui.table", 118),
      ]
      var labels = titles
      var order = [Int]()
      var widths = [CGFloat]()
      for (key, label, width) in layout {
        guard let i = keys.firstIndex(of: key) else { continue }
        labels[i] = L(label)
        order.append(i)
        widths.append(width)
      }
      order += keys.indices.filter { !order.contains($0) }
      data["columns"] = labels
      let keyIndex = keys.firstIndex(of: "key_name")
      grid.set(data, order: order, widths: widths) { row, i in
        if row[i] is NSNull { return "—" }
        let text = cellText(row[i])
        switch keys[i] {
        case "non_unique":
          if let k = keyIndex, row.indices.contains(k), cellText(row[k]) == "PRIMARY" {
            return L("index.primary")
          }
          if let k = keys.firstIndex(of: "index_type"), row.indices.contains(k),
            ["FULLTEXT", "SPATIAL"].contains(cellText(row[k]))
          {
            return cellText(row[k])
          }
          return text == "0" ? L("index.unique") : text == "1" ? L("index.regular") : text
        case "collation": return ["A": "ASC", "D": "DESC"][text] ?? text
        case "visible", "ignored", "null": return yesNo(text)
        default: return text
        }
      }
      return
    }
    if page == 2 && !lite && titles.count == 4 {
      data["columns"] = [
        "structure.constraintName", "structure.column", "structure.parent", "ui.parent_column",
      ].map { L($0) }
    }
    grid.set(data)
  }
  @objc func copyDDL() {
    if ddl.isEmpty, let ws = workspace, ddlRead == nil, ready {
      let version = revision, change = NSPasteboard.general.changeCount
      ws.readPart(.ddl, shape: shape, sql: shape.query(4), from: destination) { [weak self] result in
        guard let self, revision == version, attached, panel.presented, panel.toolContent === root,
          panel.surface == nil ? panel.isKeyWindow : workspace?.activeTool === panel,
          NSPasteboard.general.changeCount == change else { return }
        do {
          let value = try shape.definition(result.get() as? Object ?? [:])
          clipboard(value)
          describe(L("structure.copyok", ["name": shape.table]))
        } catch { describe(error.localizedDescription, error: true) }
      }
      return
    }
    guard !ddl.isEmpty else { return }
    clipboard(ddl)
    describe(L("structure.copyok", ["name": shape.table]))
  }
  var selected: [Any]? {
    let i = grid.table.selectedRow
    return grid.rows.indices.contains(i) ? grid.rows[i] : nil
  }
  var selectedName: String? {
    guard let name = selectionName else { return nil }
    if page == 1 && (shape.lite ? name.hasPrefix("sqlite_autoindex_") : name == "PRIMARY") {
      describe(L("structure.constraint"), error: true)
      return nil
    }
    return name
  }
  func saveStructure(_ statement: String, applyingOptions: Bool = false, applyingColumns: Bool = false) {
    guard applyingColumns || mayLeaveColumns() else { return }
    if applyingColumns {
      guard tableOptions?.otherChanges != true else { showWriteError(L("design.optionsPending")); return }
    } else if !applyingOptions && tableOptions?.canDiscard() == false { return }
    do { submit(try .alter(shape, sql: statement)) }
    catch { showWriteError(error.localizedDescription) }
  }

  func showWriteError(_ error: String) {
    let hint = columnDesigner?.message ?? indexDesigner?.message ?? foreignEditor?.message ?? status
    hint.stringValue = error
    hint.textColor = .systemRed
    hint.toolTip = error
  }

  func submit(_ change: TableChange) {
    guard destination.matches, attached, !panel.submitting, writable else {
      showWriteError(L("structure.changed"))
      return
    }
    destination.submit(change, panel: panel, completed: { [weak self] in
      guard let self else { return }
      if !self.destination.matches { self.panel.finishTool(.OK); return }
      self.finishEditor(nil)
      self.inlineColumns = nil
      self.originalComment = nil
      self.tableOptions?.invalidate()
      self.refresh()
    }, rejected: { [weak self] in self?.showWriteError($0) })
  }
  @objc func doubleClick() {
    guard ready, grid.table.clickedRow >= 0 else { return }
    if page == 3 { openTrigger(.source); return }
    guard writable else { return }
    if page == 0 {
      beginInline(grid.table.clickedRow, fieldAt(grid.table.clickedColumn))
    } else if page == 1 && !shape.lite {
      editField()
    }
  }
  @objc func renameField() {
    if page == 0 {
      beginInline(grid.table.selectedRow, .name)
      return
    }
    guard page == 1, writable, ready, !shape.lite, let old = selectedName else { return }
    let row = grid.table.selectedRow
    let revision = self.revision
    let column = grid.table.column(withIdentifier: .init(String(metadataKey)))
    guard row >= 0, column >= 0 else { return }
    grid.table.scrollRowToVisible(row)
    grid.table.scrollColumnToVisible(column)
    guard let cell = grid.table.view(atColumn: column, row: row, makeIfNecessary: true) else { return }
    InlineName.begin(in: cell, value: old, title: L("structure.rename"), font: TextRole.result.font) {
      [weak self] name in
      guard let self, self.page == 1, self.ready, self.revision == revision,
        self.grid.table.selectedRow == row, SQL.sameName(self.selectionName, old) else { return }
      let sql = self.shape.rename(old, to: name, index: true)
      self.recheckDefinition { owner in
        guard owner.page == 1, SQL.sameName(owner.selectionName, old) else { return }
        owner.saveStructure(sql)
      }
    }
  }
  func openTrigger(_ mode: ObjectDefinitionSheet.Mode) {
    guard ready, page == 3, let ws = workspace, ws.current === destination.tab,
      SQL.sameName(ws.database, shape.database), let name = selectionName, StoredObject.valid(name)
    else { return }
    let object = StoredObject(kind: .trigger, database: shape.database, name: name, lite: shape.lite)
    ws.showObject(object, mode: mode)
  }
  @objc func editField() {
    if page == 3 { openTrigger(.source); return }
    guard mayLeaveColumns() else { return }
    if page == 1 {
      guard canDesign, let name = selectedName else { return }
      prepareConstraint(replacing: name)
      return
    }
    guard writable, ready, !ddl.isEmpty, let name = selectedName, !shape.lite, page == 0 else {
      return
    }
    guard let existing = shape.columnDefinition(name, ddl: ddl) else {
      describe(L("structure.noDefinition"), error: true)
      return
    }
    definition(name, existing)
  }
  func definition(_ existing: String?, _ initial: String) {
    let designer = ColumnDesigner(
      shape: shape, columns: columns, existing: existing, initial: initial)
    columnDesigner = designer
    designer.target.stringValue = (workspace?.profile.str("name") ?? "") + "   /   " + shape.target
    designer.finish = { [weak self] in self?.finishEditor($0) }
    panel.toolContent = designer.root
    designer.layout()
    if !shape.lite, let ws = workspace {
      if let server = tableOptions?.options.server {
        designer.install(server)
      } else {
        designer.load(ws)
      }
    }
    if existing == nil {
      panel.focus(designer.name)
    } else if designer.full {
      panel.focus(designer.raw)
    } else {
      panel.focus(designer.type)
    }
  }
  private func finishEditor(_ sql: String?) {
    guard !panel.submitting else { return }
    if let sql {
      guard tableOptions?.canDiscard() != false else { return }
      recheckDefinition { owner in
        let current = (try? owner.columnDesigner?.sql()) ?? (try? owner.indexDesigner?.model.sql())
          ?? (try? owner.foreignEditor?.sql())
        guard SQL.sameName(current, sql) else {
          owner.showWriteError(L("inline.newer"))
          return
        }
        do { owner.submit(try .alter(owner.shape, sql: sql)) }
        catch { owner.showWriteError(error.localizedDescription) }
      }
      return
    }
    draftCheck = nil
    columnDesigner = nil
    indexDesigner = nil
    foreignEditor = nil
    if panel.toolContent !== root { panel.toolContent = root }
    layout()
    panel.focus(grid.table)
  }
  @objc func addField() {
    guard mayLeaveColumns(), writable, ready, !loadingFields, indexDesigner == nil,
      columnDesigner == nil
    else {
      return
    }
    if page == 0 {
      definition(nil, "")
      return
    }
    if page == 3, let ws = workspace, destination.matches {
      ws.objectDraft("CREATE", "TRIGGER", triggerTable: shape.table)
      return
    }
    prepareConstraint()
  }
  private func prepareConstraint(replacing index: String? = nil) {
    if columns.isEmpty, let ws = workspace {
      let token = revision
      let selected = grid.table.selectedRow
      loadingFields = true
      selectionChanged()
      add.isEnabled = false
      ws.readPart(.fields, shape: shape, sql: shape.query(0), from: destination,
        valid: { [weak self] in self?.revision == token }) { [weak self] reply in
        guard let self, self.revision == token else { return }
        self.loadingFields = false
        self.add.isEnabled = true
        self.selectionChanged()
        if let index {
          guard self.canDesign, self.grid.table.selectedRow == selected,
            SQL.sameName(self.selectionName, index)
          else { return }
        }
        do {
          guard let data = try reply.get() as? Object, !data.flag("truncated"), !data.rows.isEmpty
          else { throw PierError(L("structure.fail")) }
          self.columnDetails = data.rows
          self.columns = data.rows.compactMap { $0.first as? String }
          self.addConstraint(replacing: index)
        } catch { self.describe(error.localizedDescription, error: true) }
      }
      return
    }
    addConstraint(replacing: index)
  }
  func addConstraint(sqliteNames: [String]? = nil, replacing index: String? = nil) {
    guard !columns.isEmpty, let ws = workspace, writable, ws.owner?.active === ws,
      ws.profile.num("revision") == profileRevision, panel.toolContent === root,
      attached,
      SQL.sameName(ws.database, shape.database)
    else { return }
    if page == 1 {
      if shape.lite && sqliteNames == nil {
        let version = revision
        add.isEnabled = false
        ws.readSchema("SELECT name FROM sqlite_schema WHERE type IN ('index','table','view')",
                      from: destination) { [weak self] result in
          guard let self, self.revision == version else { return }
          self.add.isEnabled = true
          do {
            guard let data = try result.get() as? Object, !data.flag("truncated") else {
              throw PierError(L("structure.fail"))
            }
            self.addConstraint(sqliteNames: data.rows.compactMap { $0.first as? String })
          } catch { self.describe(error.localizedDescription, error: true) }
        }
        return
      }
      let fields = columnDetails.compactMap { row -> IndexColumn? in
        guard row.count >= 2, let name = row[0] as? String else { return nil }
        return IndexColumn(name: name, type: cellText(row[1]))
      }
      let key = metadataKey
      guard key >= 0 else {
        describe(L("structure.fail"), error: true)
        return
      }
      let names =
        sqliteNames ?? grid.rows.compactMap { $0.indices.contains(key) ? $0[key] as? String : nil }
      let primary =
        names.contains("PRIMARY")
        || columnDetails.contains {
          $0.indices.contains(shape.lite ? 3 : 4) && cellText($0[shape.lite ? 3 : 4]) == "PRI"
        }
      let designer = IndexDesigner(shape: shape, fields: fields, existing: names, primary: primary)
      if let index {
        guard canDesign, SQL.sameName(selectionName, index) else { return }
        do {
          let original = try ExistingIndex(
            name: index, fields: fields, headers: indexHeaders,
            rows: grid.rows, ddl: ddl)
          designer.edit(original)
        } catch {
          describe(error.localizedDescription, error: true)
          return
        }
      } else if let name = preselect,
        let field = fields.first(where: { SQL.sameName($0.name, name) })
      {
        designer.model.columns = [field]
        designer.reload(0)
      }
      preselect = nil
      indexDesigner = designer
      designer.target.stringValue = ws.profile.str("name") + "   /   " + shape.target
      designer.finish = { [weak self] in self?.finishEditor($0) }
      panel.toolContent = designer.root
      designer.layout()
      panel.focus(designer.search)
      return
    }
    guard page == 2, !shape.lite else { return }
    let editor = ForeignKeyEditor(shape: shape, columns: columns, preselect: preselect,
                                  tables: (ws.nodes.first?.children ?? []).map(\.title), source: destination)
    foreignEditor = editor
    editor.finish = { [weak self] in self?.finishEditor($0) }
    panel.toolContent = editor.root
    editor.layout()
    panel.focus(editor.name)
  }
  @objc func dropField() {
    guard mayLeaveColumns(), writable, ready, let name = selectedName else { return }
    guard page == 0 || page == 1 || (page == 2 && !shape.lite),
      tableOptions?.canDiscard() != false else { return }
    do {
      let change = try TableChange.remove(shape, page == 0 ? .column : page == 1 ? .index : .foreignKey,
                                          name: name)
      recheckDefinition { owner in
        guard SQL.sameName(owner.selectionName, name), !owner.hasInlineChanges else { return }
        owner.submit(change)
      }
    } catch { showWriteError(error.localizedDescription) }
  }
}
