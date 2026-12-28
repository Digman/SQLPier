import AppKit

extension Workspace {
  func databaseAction(_ action: DatabaseAction, target: String? = nil) {
    guard let owner, owner.active === self, let window, window.attachedSheet == nil,
      owner.permits(action.key, mysql: true, write: true),
      target.map({ SQL.sameName($0, database) }) ?? true
    else { return }
    if action == .drop {
      do { draft(try action.statement(name: database)) } catch {
        notice(error.localizedDescription)
      }
      return
    }
    DatabaseSheet(self, action: action).present(on: window)
  }

  func databaseCreated(_ name: String) {
    guard DatabaseScope.accepts(name, for: profile) else {
      updateCatalogStatus(L("database.createdHidden", ["name": name]))
      return
    }
    let scope = DatabaseScope.names(profile)
    if !scope.isEmpty {
      databaseNames = scope
    } else if !databaseNames.contains(where: { SQL.sameName($0, name) }) {
      databaseNames.append(name)
      databaseNames.sort { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    if !search.stringValue.isEmpty {
      search.stringValue = ""
      searchScope = .combined
      configureSearch()
    }
    if !SQL.sameName(database, name) {
      database = name
      newTab()
    }
    startBrowser()
    owner?.updateToolbar()
    updateCatalogStatus(L("database.created", ["name": name]))
  }
}

final class DatabaseSheet: NSObject, NSTextFieldDelegate {
  private weak var workspace: Workspace?
  private weak var tab: QueryPane?
  private let action: DatabaseAction
  private let original: String
  private let profile: Object
  private let reader = OptionReader()
  private var catalog: MySQLCatalog?
  private let sender: StartDelivery.Sender?
  private var creation: SchemaExecution?
  private var loading = true
  private var message = ""
  private var submitted = false
  private var checking = false
  private var result: String?
  var closeState: ToolCloseState {
    if submitted { return checking ? .review : .busy }
    let value = encoding.value
    let changed = action == .create ? !name.stringValue.isEmpty || !value.inherit
      : catalog.map { $0.database != value } ?? false
    return changed ? .form([name.stringValue, value.charset, value.collation]) : .clean
  }
  let name = field()
  let encoding = EncodingControls()
  let note = NSTextField(wrappingLabelWithString: "")
  let progress = NSProgressIndicator()
  let dialog: FormDialog

  init(
    _ ws: Workspace, action: DatabaseAction, sender: StartDelivery.Sender? = nil
  ) {
    workspace = ws
    tab = ws.current
    original = ws.database
    profile = ws.profile
    self.action = action
    self.sender = sender
    let creating = action == .create
    let body = Form(Design.size("dialog", "width", 430))
    name.stringValue = creating ? "" : ws.database
    name.isEditable = creating
    name.isSelectable = true
    name.font = .systemFont(ofSize: 13, weight: creating ? .regular : .medium)
    if !creating {
      name.isBezeled = false
      name.drawsBackground = false
      name.textColor = Design.text
      name.toolTip = ws.database
    }
    body.row(L("database.name"), name)
    body.row(L("options.charset"), encoding.charset)
    body.row(L("options.collation"), encoding.collation)
    note.isSelectable = true
    note.font = InterfaceType.actionFont
    note.maximumNumberOfLines = 2
    note.lineBreakMode = .byWordWrapping
    note.box(0, body.cursor + 5, body.width, 36)
    progress.style = .spinning
    progress.controlSize = .small
    progress.isDisplayedWhenStopped = false
    progress.box(1, body.cursor + 5, 16, 16)
    body.add(note, progress)
    body.frame.size.height = note.frame.maxY + 2
    let destination = [
      profile.str("name"), profile.str("host") + ":" + String(profile.num("port")),
    ]
    .joined(separator: " · ")
    dialog = FormDialog(
      L(creating ? "database.createTitle" : "database.alterTitle"), destination,
      confirm: L(creating ? "database.create" : "object.asDraft"), content: body,
      symbol: creating ? "cylinder.split.1x2" : "slider.horizontal.3", defaultAction: true, tool: true)
    super.init()
    name.delegate = self
    encoding.changed = { [weak self] in self?.edited() }
    dialog.submit = { [weak self] in self?.submit() }
    update()
  }

  func present(on window: NSWindow) {
    guard action != .drop, let workspace, workspace.window === window else { return }
    dialog.present(in: workspace, retaining: self) { [self] response in
      creation?.dismiss()
      guard response == .OK, let ws = self.workspace, let result else { return }
      guard matches(ws) else {
        if action == .create { ws.updateCatalogStatus(L("database.created", ["name": result])) }
        return
      }
      if action == .create { ws.databaseCreated(result) } else { ws.draft(result) }
    }
    if action == .create { dialog.panel.makeFirstResponder(name) }
    reader.load(workspace) { [weak self] reply in
      guard let self, self.dialog.panel.presented else { return }
      switch reply {
      case .failure(let error):
        self.install(nil, error: error.localizedDescription)
      case .success(let pair):
        guard self.action == .create else {
          self.install(pair.0)
          return
        }
        // The desktop metadata policy accepts SHOW VARIABLES. Keep only the
        // two server defaults, never assume the selected schema uses them.
        (self.sender ?? RPC.catalog)([
          "op": "query", "id": self.profile.executionID,
          "revision": self.profile.num("revision"), "sql": "SHOW VARIABLES",
        ]) { [weak self] response in
          guard let self, self.dialog.panel.presented else { return }
          let data = try? response.get() as? Object
          self.install(pair.0, defaults: Self.serverDefaults(data?.rows ?? []))
        }
      }
    }
  }

  static func serverDefaults(_ rows: Cells) -> CharacterOptions {
    var result = CharacterOptions()
    for row in rows where row.count == 2 {
      guard let key = row[0] as? String, let value = row[1] as? String,
        MySQLCatalog.token(value)
      else { continue }
      switch key.lowercased() {
      case "character_set_server": result.charset = value
      case "collation_server": result.collation = value
      default: break
      }
    }
    return result
  }

  func install(_ server: MySQLCatalog?, defaults: CharacterOptions = .init(), error: String = "") {
    loading = false
    catalog = server
    let creating = action == .create
    func caption(_ value: String) -> String {
      value.isEmpty ? L("database.default") : L("database.defaultValue", ["value": value])
    }
    if creating {
      encoding.set(
        server, value: .init(), inherit: caption(defaults.charset),
        inheritedCollation: caption(defaults.collation))
    } else if let server, server.supports(server.database) {
      encoding.set(server, value: server.database, inherit: nil)
    } else {
      catalog = nil
      message = error.isEmpty ? L("options.missing") : error
    }
    if !creating { dialog.panel.makeFirstResponder(encoding.charset) }
    update()
  }

  func controlTextDidChange(_ obj: Notification) { edited() }
  private func edited() {
    guard !submitted else { return }
    message = ""
    update()
  }

  private func matches(_ ws: Workspace) -> Bool {
    ws.owner?.active === ws && ws.current === tab && !ws.profile.flag("readonly")
      && !ws.profile.lite && ws.profile.str("id") == profile.str("id")
      && ws.profile.num("revision") == profile.num("revision")
      && (action == .create || SQL.sameName(original, ws.database))
  }

  private func update() {
    let busy = loading || (submitted && !checking)
    if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    let offset: CGFloat = busy ? 24 : 0
    note.frame.origin.x = offset
    note.frame.size.width = (note.superview?.frame.width ?? 430) - offset
    note.textColor = message.isEmpty ? Design.muted : .systemRed
    let value = name.stringValue
    var valid = true
    let text: String
    if !message.isEmpty {
      text = message
    } else if busy {
      text = L(loading ? "database.loading" : "database.creating")
    } else if action == .alter {
      text = L("database.alterHint")
      valid = catalog != nil && encoding.value != catalog?.database
    } else if !value.isEmpty, (try? action.statement(name: value)) == nil {
      text = L("database.invalidName")
      note.textColor = .systemRed
      valid = false
    } else if !value.isEmpty && !DatabaseScope.accepts(value, for: profile) {
      text = L("database.outside")
    } else {
      text = L(catalog == nil ? "database.defaultOnly" : "database.createHint")
    }
    note.stringValue = text
    note.toolTip = text
    dialog.cancel.isEnabled = !submitted || checking
    dialog.apply.isEnabled =
      !busy && action != .drop && !dialog.apply.isHidden
      && (checking || (valid && (action == .create ? !value.isEmpty : catalog != nil)))
    dialog.apply.title = L(
      checking ? "query.readStatus" : action == .create ? "database.create" : "object.asDraft")
    dialog.cancel.title = L(checking ? "ui.close" : "ui.cancel")
    dialog.layoutActions()
    if submitted {
      name.isEditable = false
      encoding.charset.isEnabled = false
      encoding.collation.isEnabled = false
    }
  }

  func submit() {
    guard dialog.apply.isEnabled, !dialog.apply.isHidden else { return }
    if checking {
      checking = false
      message = ""
      update()
      creation?.check()
      return
    }
    guard !submitted, let ws = workspace, matches(ws), let tab, !tab.running, !tab.pendingStart,
      !tab.sessionLost, !tab.closedSession, !tab.missingReceipt, tab.rowCheck == nil
    else {
      message = L("structure.changed")
      update()
      dialog.apply.isEnabled = false
      return
    }
    do {
      if action == .alter {
        result = try action.statement(name: original, encoding: encoding.value, server: catalog)
        dialog.finish(.OK)
        return
      }
      guard action == .create else { return }
      let target = name.stringValue
      guard
        let operation = SchemaExecution(
          profile: profile, send: sender,
          report: {
            [weak self] outcome in self?.receive(outcome, name: target)
          })
      else { return }
      operation.trackCleanup(in: ws, tab: tab)
      creation = operation
      submitted = true
      message = ""
      update()
      try operation.create(name: target, encoding: encoding.value, server: catalog)
    } catch { receive(.rejected(error.localizedDescription), name: name.stringValue) }
  }

  private func receive(_ outcome: SchemaExecution.Outcome, name target: String) {
    switch outcome {
    case .applied:
      result = target
      dialog.finish(.OK)
    case .missing:
      checking = true
      message = L("database.unknown")
      update()
    case .indeterminate(let detail):
      checking = true
      message = [L("database.uncertain"), detail].filter { !$0.isEmpty }.joined(separator: " ")
      dialog.apply.isHidden = true
      update()
    case .rejected(let error):
      creation = nil
      submitted = false
      name.isEditable = action == .create
      encoding.charset.isEnabled = catalog != nil
      encoding.collation.isEnabled = !encoding.value.charset.isEmpty
      message = error
      update()
      dialog.panel.makeFirstResponder(action == .create ? name : encoding.charset)
    }
  }
}

extension SchemaExecution {
  func trackCleanup(in ws: Workspace, tab: QueryPane?) {
    let app = NSApp.delegate as? App
    onClosing = { [weak app] in app?.pendingCloses += 1 }
    onClose = { [weak ws, weak app, weak tab] released in
      if !released {
        let warning = L("database.cleanup")
        ws?.updateCatalogStatus(warning, failure: true)
        // Object loading can replace the status immediately after creation.
        // Keep the warning in the initiating tab without clearing a pending error.
        if let tab, tab.messages.deliveryFailure == nil { tab.messages.rejected(warning) }
      }
      app?.finishedClose(released ? nil : L("database.cleanup"))
    }
  }
}
