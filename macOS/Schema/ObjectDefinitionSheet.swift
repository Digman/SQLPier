import AppKit

extension Workspace {
  func selectedObject(_ kind: StoredObject.Kind) -> Node? {
    guard tree.selectedRow >= 0, let item = tree.item(atRow: tree.selectedRow) as? Node else {
      return nil
    }
    if kind == .view { return item.kind == "view" ? item : nil }
    guard item.kind == "asset", let parent = tree.parent(forItem: item) as? Node,
      parent.kind == "category", objectKind(parent) == kind.rawValue
    else { return nil }
    return item
  }

  func chooseObject(_ kind: StoredObject.Kind, dropping: Bool) -> String? {
    let title = L("object.target", ["kind": L(kind.key)])
    let list: [Node]
    if kind == .view { list = nodes.dropFirst().first?.children ?? [] }
    else { list = nodes.first(where: { $0.kind == "category" && objectKind($0) == kind.rawValue })?.children ?? [] }
    let picker = SchemaNamePicker(title, names: list.filter { $0.kind != "pending" }.map(\.title),
      source: kind == .view ? TableTarget(self) : nil, objects: .views)
    let fields = Form(410)
    fields.row("", picker.control)
    let caption = L(dropping ? "object.dropTitle" : "object.definition", ["kind": L(kind.key)])
    let dialog = FormDialog(caption, database + " · " + title,
      confirm: L(dropping ? "object.asDraft" : "ui.open"), content: fields,
      symbol: dropping ? "trash" : "doc.text.magnifyingglass", defaultAction: true)
    dialog.requireText([picker.control])
    return dialog.run() ? picker.control.stringValue : nil
  }

  func presentObject(_ kind: StoredObject.Kind, mode: ObjectDefinitionSheet.Mode) {
    let key =
      kind.rawValue
      + (mode == .source ? ".ui.definition" : mode == .rename ? ".object.rename" : ".object.alter")
    guard owner?.permits(key) == true, let parent = window, let origin = current,
      parent.attachedSheet == nil,
      owner?.active === self, !database.isEmpty, !profile.lite || kind.sqlite,
      mode == .source || !profile.flag("readonly"),
      mode != .rename || kind.canRename
    else { return }
    let db = database
    let revision = refreshID
    let name = selectedObject(kind)?.title ?? chooseObject(kind, dropping: false)
    guard let name, current === origin, parent.attachedSheet == nil, revision == refreshID,
      SQL.sameName(db, database), owner?.active === self, window === parent
    else { return }
    guard StoredObject.valid(name) else {
      notice(L("object.invalidName"))
      return
    }
    let object = StoredObject(kind: kind, database: db, name: name, lite: profile.lite)
    showObject(object, mode: mode)
  }

  func showObject(_ object: StoredObject, mode: ObjectDefinitionSheet.Mode) {
    guard let origin = current, let owner, owner.active === self, window?.attachedSheet == nil,
      SQL.sameName(object.database, database), object.lite == profile.lite,
      !origin.closedSession, !origin.sessionLost, !origin.missingReceipt, !origin.running,
      mode == .source || !profile.flag("readonly"), mode != .rename || object.kind.canRename
    else { return }
    if let existing = owner.toolsOpen.first(where: {
      guard $0.source === origin, let sheet = $0.controller as? ObjectDefinitionSheet else { return false }
      return sheet.represents(object)
    }), let sheet = existing.controller as? ObjectDefinitionSheet {
      existing.displayTool()
      sheet.show(mode)
      return
    }
    let info = ObjectDefinitionSheet(object, mode: mode, workspace: self, tab: origin)
    info.present(in: owner, tab: origin)
  }
}

final class ObjectDefinitionSheet: NSObject, NSTextFieldDelegate {
  enum Mode: Int { case source, alter, rename }
  let panel = ToolPanel(
    contentRect: NSRect(x: 0, y: 0, width: 770, height: 477),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  private weak var workspace: Workspace?
  private weak var origin: QueryPane?
  private let revision: Int
  private let id: String, object: StoredObject
  private let writable: Bool
  private var mode: Mode
  private var source: StoredObject.Source?
  private var reader: CatalogReader?
  private var closing = false
  private var afterClose: String?
  private var edits: String?, initial: String?
  var dirty: Bool { initial != nil && initial != (mode == .alter ? code.string : edits) }
  var closeState: ToolCloseState {
    if reader != nil || closing { return .busy }
    guard dirty || !SQL.sameName(rename.stringValue, object.name) else { return .clean }
    return .form([draftText, rename.stringValue])
  }
  private let root = Panel(Design.canvas), header = Panel(Design.surface)
  private let footer = Panel(.windowBackgroundColor)
  private let title = label("", InterfaceType.panelTitle, .semibold),
    detail = label("", InterfaceType.caption)
  private let status = label("", 11.5)
  private let icon = NSImageView()
  private let code = Editor()
  private let rename = field("", L("object.newNameLabel"))
  private let renameLabel = label(L("object.newNameLabel"), 12, .medium)
  private let modes = NSSegmentedControl()
  private let spinner = NSProgressIndicator()
  private lazy var scroll = scrollPane(code, horizontal: false)
  private lazy var close = NSButton(title: L("ui.close"), target: self, action: #selector(dismiss))
  private lazy var copy = NSButton(
    title: L("ui.copy"), target: self, action: #selector(copyDefinition))
  private lazy var open = NSButton(
    title: L("object.openEditor"), target: self, action: #selector(openEditor))

  init(_ object: StoredObject, mode: Mode, workspace: Workspace, tab: QueryPane) {
    self.object = object
    self.mode = mode
    self.origin = tab
    self.workspace = workspace
    self.id = workspace.profile.str("id")
    self.revision = workspace.profile.num("revision")
    self.writable = !workspace.profile.flag("readonly")
    super.init()
    panel.contentMinSize = NSSize(width: 590, height: 340)
    panel.title = object.title
    panel.workTitle = object.name + " · " + L(object.kind.key)
    panel.preferredSave = open
    panel.contentView = root
    title.stringValue = object.name
    title.toolTip = object.target
    detail.stringValue = [L(object.kind.key), workspace.profile.str("name"), object.database]
      .joined(separator: " · ")
    detail.toolTip = detail.stringValue
    detail.textColor = Design.muted
    let symbol: String
    switch object.kind {
    case .view: symbol = "rectangle.on.rectangle"
    case .trigger: symbol = "bolt.fill"
    case .event: symbol = "calendar.badge.clock"
    case .procedure: symbol = "gearshape.2"
    case .function: symbol = "function"
    }
    icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: L(object.kind.key))?
      .withSymbolConfiguration(.init(pointSize: 19, weight: .medium))
    icon.contentTintColor = Design.accent
    let labels = ["object.source", "object.editPreview", "object.renamePreview"]
    modes.segmentCount = !writable ? 1 : object.kind.canRename ? 3 : 2
    for i in 0..<modes.segmentCount { modes.setLabel(L(labels[i]), forSegment: i) }
    modes.segmentStyle = .rounded
    modes.selectedSegment = mode.rawValue
    modes.setAccessibilityLabel(L("object.caption"))
    modes.isEnabled = false
    modes.target = self
    modes.action = #selector(switchMode)
    code.configureLiteralInput()
    code.isEditable = false
    code.allowsUndo = true
    code.isSelectable = true
    code.usesFindBar = true
    code.font = TextRole.sql.font
    code.backgroundColor = Design.canvas
    code.textColor = Design.text
    code.textContainerInset = NSSize(width: Design.size("editor", "gutter", 54), height: 14)
    code.isVerticallyResizable = true
    code.isHorizontallyResizable = false
    code.textContainer?.widthTracksTextView = true
    code.autoresizingMask = [.width]
    code.setAccessibilityLabel(object.title)
    rename.stringValue = object.name
    rename.delegate = self
    rename.setAccessibilityLabel(L("object.newNameLabel"))
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    header.edges = .minYEdge
    footer.edges = .maxYEdge
    close.useLocalKey("\u{1b}")
    open.useLocalKey("\r", .command)
    for button in [close, copy, open] { button.bezelStyle = .rounded }
    open.isEnabled = false
    copy.isEnabled = false
    header.add(icon, title, detail, modes, renameLabel, rename)
    footer.add(status, spinner, close, copy, open)
    root.add(header, scroll, footer)
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }

  private func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let renameActive = mode == .rename
    let stacked = w < 690 && modes.segmentCount == 3
    let barHeight: CGFloat = 64 + (renameActive ? 36 : 0) + (stacked ? 32 : 0)
    let controls = min(w - 36, modes.intrinsicContentSize.width + 8)
    let infoWidth = w - 74 - (stacked ? 0 : controls + 12)
    header.box(0, h - barHeight, w, barHeight)
    icon.box(16, barHeight - 47, 30, 30)
    title.box(54, barHeight - 31, infoWidth, 22)
    detail.box(54, barHeight - 50, infoWidth, 17)
    modes.box(stacked ? 16 : w - controls - 16, barHeight - (stacked ? 85 : 45), controls, 26)
    renameLabel.isHidden = !renameActive
    rename.isHidden = !renameActive
    renameLabel.box(18, 13, 95, 20)
    rename.box(114, 10, w - 132, 25)
    scroll.box(0, 54, w, h - barHeight - 54)
    code.frame.size.width = scroll.contentSize.width
    footer.box(0, 0, w, 54)
    spinner.box(15, 19, 16, 16)
    let left: CGFloat = reader == nil ? 16 : 40
    let edge = DialogActions(width: w, centerY: 27).trailing([
      (copy, 104), (close, 88), (open, 140),
    ])
    status.box(left, 17, edge - left - DialogActions.gap, 21)
  }

  func represents(_ candidate: StoredObject) -> Bool {
    object.kind == candidate.kind && SQL.sameName(object.target, candidate.target)
  }

  func show(_ next: Mode) {
    guard source != nil, !closing, mode != next else { return }
    modes.selectedSegment = next.rawValue
    switchMode()
  }

  /// A metadata response stays attached to the original object while another
  /// page is visible. User commands additionally require the original session.
  private var attached: Bool {
    guard let ws = workspace, let tab = origin, panel.source === tab,
      panel.host === ws.owner, tab.workspace === ws, !tab.closedSession,
      ws.tabs.contains(where: { $0 === tab }), revision == ws.profile.num("revision"),
      id == ws.profile.str("id"), !writable || !ws.profile.flag("readonly")
    else { return false }
    return SQL.sameName(tab.dbName, object.database)
  }

  private var matches: Bool {
    guard attached, let ws = workspace, ws.current === origin, ws.owner?.active === ws,
      SQL.sameName(ws.database, object.database) else { return false }
    return panel.surface == nil || ws.activeTool === panel
  }

  private func setStatus(_ message: String, failure: Bool = false) {
    status.stringValue = message
    status.toolTip = message
    status.textColor = failure ? .systemRed : Design.muted
  }

  func present(in owner: MainWindow, tab: QueryPane) {
    guard let ws = workspace else { return }
    panel.present(in: owner, for: tab, retaining: self, page: .object, cancel: { [weak self] in
      self?.dismiss()
    }) { [weak self] _ in self?.didClose() }
    let reader: CatalogReader
    do { reader = try ws.schemaReader(object.readSQL, database: object.database, from: tab) }
    catch { fail(error); return }
    self.reader = reader
    spinner.startAnimation(nil)
    layout()
    setStatus(L("object.reading", ["name": object.name]))
    let prior = reader.onFinish
    reader.onFinish = { [weak self] error in
      prior?(error)
      guard let self, self.closing else { return }
      self.reader = nil
      self.spinner.stopAnimation(nil)
      if let error {
        self.closing = false
        self.close.isEnabled = true
        self.fail(error)
      } else {
        self.end()
      }
    }
    var entries = Cells()
    var invalid = false
    reader.start { [weak self, weak reader] rows, done, error in
      guard let self, let reader, self.reader === reader, !self.closing else { return }
      if rows.count > 1 - entries.count { invalid = true } else { entries += rows }
      guard done else { return }
      self.reader = nil
      self.spinner.stopAnimation(nil)
      do {
        if let error { throw error }
        guard self.attached else { throw PierError(L("object.stale")) }
        guard !invalid, reader.finalCount == 1 else { throw PierError(L("object.unavailable")) }
        self.source = try self.object.source(["columns": reader.headers, "rows": entries])
        self.modes.isEnabled = true
        self.render(focus: self.matches)
      } catch { self.fail(error) }
    }
  }
  private func fail(_ error: Error) {
    let message =
      (error as? PierError)?.policy == true ? L("object.unsupported") : error.localizedDescription
    setStatus(L("object.unavailable"), failure: true)
    code.string = message
    open.isEnabled = false
    copy.isEnabled = false
    modes.isEnabled = false
    layout()
  }

  @objc private func switchMode() {
    guard let next = Mode(rawValue: modes.selectedSegment) else { return }
    if mode == .alter { edits = code.string }
    mode = next
    render(focus: true)
  }

  func controlTextDidChange(_ event: Notification) {
    if mode == .rename { render(focus: false) }
  }

  private func render(focus: Bool) {
    guard let source else { return }
    layout()
    open.title = L(mode == .source ? "object.openEditor" : "object.asDraft")
    if panel.surface == nil { open.refreshLocalHint() }
    else { panel.refreshSaveHint() }
    do {
      let text: String
      if mode == .source {
        text = source.text
        let attributes = source.attributes.map { $0.0 + "  " + $0.1 }.joined(separator: " · ")
        setStatus(attributes.isEmpty ? L("object.noEffect") : attributes)
      } else {
        guard writable else { throw PierError(L("ui.read_only_connection")) }
        text = try object.draft(
          from: source.text, rename: mode == .rename ? rename.stringValue : nil)
        setStatus(L("object.noEffect"))
      }
      code.isEditable = mode == .alter && writable
      if mode == .alter {
        initial = text
        code.string = edits ?? text
        panel.draftSQL = { [weak self] in self?.draftText ?? "" }
      } else {
        code.string = text
        if edits == nil { panel.draftSQL = nil }
      }
      code.undoManager?.removeAllActions(withTarget: code)
      code.highlight()
      code.scrollToBeginningOfDocument(nil)
      copy.isEnabled = true
      open.isEnabled = true
    } catch {
      code.string = ""
      setStatus(error.localizedDescription, failure: true)
      copy.isEnabled = false
      open.isEnabled = false
    }
    if focus {
      if mode == .rename {
        panel.focus(rename)
        rename.selectText(nil)
      } else {
        panel.focus(code)
      }
    }
  }

  private var draftText: String { mode == .alter ? code.string : edits ?? "" }

  @objc private func copyDefinition() {
    guard matches, !code.string.isEmpty, copy.isEnabled else {
      fail(PierError(L("object.stale")))
      return
    }
    QueryPane.publishText(code.string, to: .general)
    code.window?.makeFirstResponder(code)
  }
  @objc private func openEditor() {
    guard matches, let source, open.isEnabled else {
      fail(PierError(L("object.stale")))
      return
    }
    do {
      let draft =
        try mode == .source
        ? object.editorSource(source.text)
        : object.draft(from: source.text, rename: mode == .rename ? rename.stringValue : nil)
      guard mode != .rename || SQL.sameName(draft, code.string) else {
        throw PierError(L("object.stale"))
      }
      if mode == .alter {
        guard initial == draft, !code.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw PierError(L("object.cannotEdit")) }
        afterClose = code.string
      } else {
        guard mayDiscard() else { return }
        afterClose = draft
      }
      end()
    } catch { setStatus(error.localizedDescription, failure: true) }
  }
  private func mayDiscard() -> Bool {
    !dirty || alert(L("work.discardObject"), confirm: L("field.remove"))
  }

  @objc private func dismiss() {
    guard !closing, mayDiscard() else { return }
    guard let reader else {
      end()
      return
    }
    closing = true
    close.isEnabled = false
    setStatus(L("object.cancelRead"))
    reader.cancel()
  }

  private func end() {
    panel.finishTool(afterClose == nil ? .cancel : .OK)
  }
  private func didClose() {
    guard let tab = origin, let text = afterClose, let ws = workspace, ws.owner?.active === ws,
      ws.current === tab, tab.workspace === ws, !tab.closedSession, id == ws.profile.str("id"),
      ws.profile.num("revision") == revision, SQL.sameName(ws.database, object.database),
      !writable || !ws.profile.flag("readonly")
    else { return }
    ws.draft(text)
  }
}
