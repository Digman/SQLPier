import AppKit

extension MainWindow {
  static let paneKeys = ["ui.sidebar", "ui.results_2", "ui.editor"]

  private func pane(_ key: String) -> (NSSplitView, NSView)? {
    guard let ws = active, let tab else { return nil }
    switch key {
    case "ui.sidebar": return (ws.split, ws.side)
    case "ui.results_2": return (tab.divider, tab.bottom)
    case "ui.editor": return (tab.divider, tab.top)
    default: return nil
    }
  }

  func viewState(_ key: String) -> NSControl.StateValue {
    if let (split, view) = pane(key) {
      return view.isHidden || split.isSubviewCollapsed(view) ? .off : .on
    }
    let enabled: Bool
    switch key {
    case "ui.compact_table": enabled = Preferences.rows == 17
    case "classic.grid", "classic.text":
      enabled = tab?.mode.isEmpty == true && tab?.textMode == (key == "classic.text")
    case "menu.iconsOnly": enabled = nativeBar.displayMode == .iconOnly
    case "menu.iconsAndText":
      enabled = nativeBar.displayMode == .iconAndLabel || nativeBar.displayMode == .default
    default: enabled = false
    }
    return enabled ? .on : .off
  }

  func togglePane(_ key: String) {
    guard let (split, view) = pane(key), let tab else { return }
    let hide = viewState(key) == .on
    if hide && split === tab.divider {
      let other = view === tab.bottom ? tab.top : tab.bottom
      other.isHidden = false
    }
    view.isHidden = hide
    split.adjustSubviews()
    if !hide && split.isSubviewCollapsed(view) {
      let extent = split.isVertical ? split.bounds.width : split.bounds.height
      split.setPosition(floor(extent * (split === tab.divider ? 0.5 : 0.25)), ofDividerAt: 0)
    }
    if hide, let focused = window?.firstResponder as? NSView, focused.isDescendant(of: view) {
      focus(tab.top.isHidden ? .output : .editor)
    }
  }
}

extension App {
  private var connectionWindow: MainWindow? {
    guard let key = NSApp.keyWindow else { return restoreMainWindow() }
    return connectionTarget(for: key)
  }
  private var canManageConnections: Bool {
    guard NSApp.modalWindow == nil else { return false }
    guard let key = NSApp.keyWindow ?? preferredWorkspace?.window else { return true }
    return connectionTarget(for: key) != nil
  }

  func installMenus() {
    let main = NSMenu()
    let app = NSMenu(title: "SQLPier")
    main.addItem(withTitle: app.title, action: nil, keyEquivalent: "").submenu = app
    applicationMenu(app)
    fileMenu(main.group("ui.file"))
    let edit = main.group("ui.edit")
    favoritesMenu(main.group("menu.favorites"))
    databaseMenu(main.group("ui.database"))
    tableMenu(main.group("menu.table"))
    objectsMenu(main.group("menu.objects"))
    queryMenu(main.group("ui.query_2"))
    // Register the primary table templates and query refresh shortcut before their Edit entries.
    editMenu(edit)
    viewMenu(main.group("ui.view"))
    toolsMenu(main.group("menu.tools"))
    advancedMenu(main.group("menu.power"))
    transactionsMenu(main.group("menu.transactions"))
    let window = main.group("ui.window")
    NSApp.windowsMenu = window
    addNumberedNavigation(window, connections: true)
    addNumberedNavigation(window, connections: false)
    let help = main.group("ui.help")
    help.addItem(CommandItem(L("ui.user_guide")) { [weak self] in
      self?.guide.showWindow(nil)
      self?.guide.window?.makeKeyAndOrderFront(nil)
    })
    help.addItem(CommandItem(L("menu.help")) { [weak self] in self?.settings.present(4) })
    help.divide()
    for (title, url) in ProjectInfo.links {
      help.addItem(CommandItem(title) { NSWorkspace.shared.open(url) })
    }
    NSApp.mainMenu = main
    Shortcuts.shared.install(main)
  }

  private func bind(
    _ m: NSMenu, _ id: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command],
    title: String? = nil, mysql: Bool = false, write: Bool = false, _ block: @escaping () -> Void
  ) {
    let item = CommandItem(title ?? L(id), block, key: key, flags: mods)
    item.available = { [weak self, weak item] in
      if MainWindow.paneKeys.contains(id) || [
        "ui.compact_table", "menu.iconsOnly", "menu.iconsAndText", "classic.grid", "classic.text",
      ].contains(id), let item {
        item.state = self?.current?.viewState(id) ?? .off
      }
      if id == "menu.autoProfile" {
        item?.state = self?.current?.tab?.profileQueries == true ? .on : .off
      }
      if id == "work.pin" { item?.state = self?.current?.active?.pagePinned == true ? .on : .off }
      if id == "ui.save_sql_2" {
        let title = self?.current?.contextualSaveTitle ?? L(id)
        if let item, item.title != title {
          item.title = title
          Shortcuts.shared.describe(item, as: id)
        }
      }
      if id == Shortcuts.refreshView { return self?.viewRefreshTarget != nil }
      if id == "ui.find", let comparison = self?.detachedComparison { return comparison.canFind }
      if id == Shortcuts.run && Shortcuts.shared.matches(id, Shortcuts.contextual),
        self?.current?.editorHasFocus != true { return false }
      if id == "ui.new_window" { return true }
      if id == "ui.connect" || id == "profiles.add" {
        return self?.canManageConnections == true
      }
      if id == "ui.close_tab" && self?.current == nil { return NSApp.keyWindow != nil }
      return self?.current?.permits(id, mysql: mysql, write: write) == true
    }
    Shortcuts.shared.register(id, item)
    m.addItem(item)
  }

  private func add(
    _ menu: NSMenu, _ key: String, _ shortcut: String = "",
    _ flags: NSEvent.ModifierFlags = [.command], mysql: Bool = false, write: Bool = false,
    command: String? = nil, block: @escaping (MainWindow) -> Void
  ) {
    let title =
      key.hasPrefix("ui.") || key.hasPrefix("menu.") || key.hasPrefix("classic.") ? L(key) : key
    bind(menu, command ?? key, shortcut, flags, title: title, mysql: mysql, write: write) {
      [weak self] in
      if let window = self?.current { block(window) }
    }
  }

  private func applicationMenu(_ app: NSMenu) {
    func cmd(
      _ title: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command],
      _ block: @escaping () -> Void
    ) {
      app.addItem(CommandItem(title, block, key: key, flags: mods))
    }
    cmd(L("ui.about_sqlpier")) {
      NSApp.orderFrontStandardAboutPanel(options: ProjectInfo.aboutOptions())
    }
    #if SQLPIER_UPDATES || SQLPIER_LOCAL
      MainActor.assumeIsolated {
        let updates = SoftwareUpdates.shared
        let check = CommandItem(L("updates.check")) { updates.check() }
        check.available = { updates.canCheck }
        app.addItem(check)
      }
    #endif
    cmd(L("settings.title") + "…", ",") { self.settings.present(self.settings.page) }
    app.divide()
    cmd(L("ui.hide"), "h") { NSApp.hide(nil) }
    let toMenu = CommandItem(L("status.collapse")) { [weak self] in self?.hideToMenuBar() }
    toMenu.available = { [weak self] in self?.statusMenu.enabled == true }
    app.addItem(toMenu)
    app.divide()
    cmd(L("ui.quit_sqlpier"), "q") { NSApp.terminate(nil) }
  }

  private func fileMenu(_ file: NSMenu) {
    bind(file, "ui.new_window", "n") { self.makeWindow() }
    bind(file, "ui.connect", "k") { self.connectionWindow?.connections() }
    bind(file, "profiles.add", "k", [.command, .shift]) {
      self.connectionWindow?.connectionForm("")
    }
    add(file, "menu.same", "n", [.command, .shift]) { w in
      if let ws = w.active { w.open(ws.profile, binding: ws.connectionOwner) }
    }
    let transferMenu = file.group("transfer.manage")
    for (key, action) in [
      ("transfer.ace", TransferAction.localAce), ("transfer.file", .file), ("transfer.export", .export),
    ] {
      let item = CommandItem(L(key)) { [weak self] in self?.connectionWindow?.transfer(action) }
      item.available = { [weak self] in self?.canManageConnections == true }
      transferMenu.addItem(item)
    }
    let reveal = CommandItem(L("transfer.reveal")) { [weak self] in self?.connectionWindow?.revealLibrary() }
    reveal.available = { [weak self] in self?.canManageConnections == true }
    transferMenu.addItem(.separator())
    transferMenu.addItem(reveal)
    file.divide()
    bind(file, "ui.new_query", "t") { self.current?.active?.newTab() }
    bind(file, "ui.open_sql_2", "o") { self.current?.openSQL() }
    recentSQL = file.group("menu.recents")
    reloadRecentSQL()
    bind(file, "dataRun.large") { self.current?.chooseScript() }
    bind(file, "ui.save_sql_2", "s") {
      self.current?.saveCurrentPage()
    }
    add(file, "menu.saveAs", "s", [.command, .option]) { $0.saveSQL(saveAs: true) }
    let export = file.group("menu.exportFormat")
    for format in ResultFormat.allCases {
      let key = format == .html ? "h" : format == .xml ? "x" : ""
      add(
        export, format.rawValue + "…", key, [.command, .control],
        command: "export." + format.rawValue
      ) {
        $0.tab?.exportRows(as: format)
      }
    }
    let session = file.group("menu.sessions")
    add(session, "menu.saveSession", "s", [.command, .shift]) { $0.saveWorkspace() }
    add(session, "menu.openSession", "o", [.command, .shift]) { $0.restoreWorkspace() }
    file.divide()
    add(file, "menu.rename", "l", [.command, .option]) { $0.active?.renameTab() }
    bind(file, "work.pin") { self.current?.active?.togglePin() }
    bind(file, "work.detach") { self.current?.active?.detachPage() }
    bind(file, "work.reopen", "t", [.command, .shift]) { self.current?.active?.reopenLastPage() }
    file.divide()
    bind(file, "ui.close_tab", "w") {
      if let w = self.current {
        w.active?.closeCurrent()
      } else {
        NSApp.keyWindow?.performClose(nil)
      }
    }
    bind(file, "ui.close_window", "w", [.command, .shift]) {
      self.current?.window?.performClose(nil)
    }
    file.divide()
    add(file, "menu.closeAll") { $0.disconnectAll() }
  }

  private var detachedComparison: ComparisonSheet? {
    guard !terminating, NSApp.modalWindow == nil, let panel = NSApp.keyWindow as? ComparePanel,
      panel.surface == nil, panel.attachedSheet == nil else { return nil }
    return panel.comparison
  }

  private func editMenu(_ edit: NSMenu) {
    for (name, key, selector) in [
      (L("ui.undo"), "z", "undo:"), (L("ui.redo"), "Z", "redo:"), (L("ui.cut"), "x", "cut:"),
      (L("ui.copy"), "c", "copy:"), (L("ui.paste"), "v", "paste:"),
      (L("ui.select_all"), "a", "selectAll:"),
    ] {
      edit.addItem(withTitle: name, action: Selector(selector), keyEquivalent: key)
    }
    edit.divide()
    bind(edit, "ctx.copyWithNames", "c", [.command, .shift]) {
      self.current?.tab?.copyFromFocusedGrid(headers: true, whole: false)
    }
    bind(edit, "grid.copyWhole", "c", [.command, .control]) {
      self.current?.tab?.copyFromFocusedGrid(headers: false, whole: true)
    }
    bind(edit, "grid.copyMarkdown") { self.current?.tab?.copyMarkdownTable() }
    bind(edit, "grid.markdownReport") { self.current?.tab?.copyMarkdownReport() }
    add(edit, "menu.copyNormalized", "c", [.command, .shift, .option]) { $0.tab?.copyNormalized() }
    edit.divide()
    bind(edit, "ui.find", "f") {
      if let page = self.detachedComparison { page.focusSearch(); return }
      switch self.current?.active?.activeTool?.controller {
      case let page as ResultComparison: page.focusSearch()
      case let page as ComparisonSheet: page.focusSearch()
      default: self.current?.tab?.findInOutputOrEditor()
      }
    }
    add(edit, "menu.next", "g") { $0.tab?.findInOutputOrEditor(.nextMatch) }
    bind(edit, "grid.previousMatch", "g", [.command, .shift]) { self.current?.tab?.findInOutputOrEditor(.previousMatch) }
    add(edit, "menu.replace", "f", [.command, .option]) {
      $0.tab?.editor.findAction(.showReplaceInterface)
    }
    add(edit, "menu.goto", "l") { $0.tab?.editor.goToLine() }
    edit.divide()
    bind(edit, "ui.complete", "j") { self.current?.tab?.editor.complete(nil) }
    let assist = edit.group("editor.assist")
    assist.delegate = editorAssist
    add(edit, "menu.insertfile") { $0.insertFile() }
    addTemplates(to: edit.group("menu.templates"))
    add(edit, "menu.upper") { $0.tab?.editor.transformSelection("upper") }
    add(edit, "menu.lower") { $0.tab?.editor.transformSelection("lower") }
    add(edit, "menu.comment", "/") { $0.tab?.editor.transformSelection("comment") }
    add(edit, "menu.uncomment", "/", [.command, .shift]) {
      $0.tab?.editor.transformSelection("uncomment")
    }
    edit.divide()
    add(edit, "menu.refresh", command: "ui.refresh") { $0.active?.refresh() }
    add(edit, "menu.collapse") { $0.active?.tree.collapseItem(nil, collapseChildren: true) }
    edit.divide()
    add(edit, "menu.prevTab", "[", [.command, .shift]) { $0.active?.shift(-1) }
    add(edit, "menu.nextTab", "]", [.command, .shift]) { $0.active?.shift(1) }
    bind(edit, "command.palette", "p", [.command, .shift]) {
      if let w = self.current { CommandPalette().present(in: w) }
    }
  }

  private func favoritesMenu(_ favorites: NSMenu) {
    bind(favorites, "ui.query_favorites", "b", [.command, .shift]) { self.current?.favorites() }
    bind(favorites, "ui.query_history", "y", [.command, .option]) {
      self.current?.tab?.pickHistory()
    }
    add(favorites, "menu.addFavorite") { _ = $0.addFavorite() }
    add(favorites, "menu.pickFavorite") { $0.favorites(preferInsert: true) }
    favorites.delegate = favoriteCommands
  }

  private func databaseMenu(_ database: NSMenu) {
    bind(database, "ui.connect") { self.connectionWindow?.connections() }
    bind(database, "ui.disconnect") { self.current?.disconnect() }
    bind(database, "ui.open_connection_in_new_window") {
      if let ws = self.current?.active { self.makeWindow()?.open(ws.profile, binding: ws.connectionOwner) }
    }
    database.divide()
    bind(database, "ui.compare") { self.current?.splitCompare() }
    bind(database, "ui.compare_both_results") { self.current?.compare() }
    add(database, "menu.databaseCopy", mysql: true) { $0.active?.openDatabaseCopy() }
    database.divide()
    for action in DatabaseAction.allCases {
      add(database, action.key, mysql: true, write: true) { $0.active?.databaseAction(action) }
    }
    add(database, "ui.create_table", write: true) { $0.active?.designTable() }
    database.divide()
    add(database, L("schema.export"), "s", [.command, .option, .shift], command: "schema.export") {
      $0.active?.exportSchema()
    }
    add(database, "menu.relationships") { $0.active?.relationships() }
  }

  private func addTemplates(to menu: NSMenu) {
    for word in ["SELECT", "INSERT", "UPDATE", "DELETE"] {
      add(menu, word) { $0.active?.template(word) }
    }
  }

  private func tableMenu(_ table: NSMenu) {
    func addTableTools(_ menu: NSMenu, _ commands: [Workspace.TableTool], write: Bool = false) {
      for tool in commands {
        add(menu, tool.rawValue, write: write) { $0.active?.tableTools(tool) }
      }
    }
    bind(table, "ui.browse", "b", [.command, .option]) { self.current?.active?.browseSelection() }
    add(table, "menu.stickyTab") { $0.active?.openSelected(separate: true) }
    bind(table, "structure.open", "i", [.command, .option]) {
      self.current?.active?.showStructure()
    }
    bind(table, "ui.indexes", "i", [.command, .shift]) { self.current?.active?.showStructure(1) }
    bind(table, "structure.show") { self.current?.active?.showStructure(4) }
    bind(table, "structure.copy", "c", [.command, .option]) {
      self.current?.active?.copyDefinition()
    }
    table.divide()
    bind(table, "ui.table_tools") { self.current?.active?.tableTools() }
    bind(table, "ui.edit_rows") { self.current?.tab?.editRows() }
    bind(table, "ui.import_csv") { self.current?.importCSV() }
    bind(table, "ui.export_results", "e", [.command, .shift]) { self.current?.tab?.exportRows() }
    table.divide()
    addTemplates(to: table.group("menu.sql"))
    add(table, "menu.alterTable", mysql: true, write: true) { $0.active?.showStructure() }
    addTableTools(table, [.addColumn, .createIndex], write: true)
    let fields = table.group("menu.columns")
    addTableTools(fields, [.relations, .triggers])
    fields.divide()
    addTableTools(fields, [.foreignKey], write: true)
    addTableTools(table, [.preview, .filter])
    table.divide()
    addTableTools(table, [.createTable], write: true)
    add(table, "menu.copyToDatabase", mysql: true) { window in
      guard let ws = window.active, let shape = ws.shape, !shape.view else { return }
      ws.openDatabaseCopy(database: shape.database, table: shape.table)
    }
    for key in ["menu.duplicate", "menu.renameTable"] {
      add(table, key, write: true) { $0.active?.tableAction(key) }
    }
    let manage = table.group("ctx.manageTable")
    add(manage, "menu.check") { $0.active?.tableAction("menu.check") }
    for key in ["menu.analyzeTable", "menu.optimizeTable"] {
      add(manage, key, mysql: true, write: true) { $0.active?.maintenance(key) }
    }
    manage.divide()
    for key in ["menu.emptyTable", "menu.dropTable"] {
      add(manage, key, write: true) { $0.active?.tableAction(key) }
    }
  }

  private func objectsMenu(_ objects: NSMenu) {
    for type in StoredObject.Kind.allCases {
      let menu = objects.group(type.key)
      let kind = type.rawValue
      add(menu, "menu.create", mysql: !type.sqlite, write: true, command: kind + ".menu.create") {
        $0.active?.objectDraft("CREATE", kind)
      }
      add(menu, L("object.show"), mysql: !type.sqlite, command: kind + ".ui.definition") {
        $0.active?.presentObject(type, mode: .source)
      }
      add(
        menu, L("object.alter"), mysql: !type.sqlite, write: true, command: kind + ".object.alter"
      ) {
        $0.active?.presentObject(type, mode: .alter)
      }
      if type.canRename {
        add(
          menu, L("object.rename"), mysql: !type.sqlite, write: true,
          command: kind + ".object.rename"
        ) {
          $0.active?.presentObject(type, mode: .rename)
        }
      }
      menu.addItem(.separator())
      add(menu, "menu.drop", mysql: !type.sqlite, write: true, command: kind + ".menu.drop") {
        $0.active?.objectDraft("DROP", kind)
      }
    }
  }

  private func queryMenu(_ sql: NSMenu) {
    bind(sql, "ui.run_selection_or_current", "r") { self.current?.tab?.run() }
    bind(sql, "ui.run_all_2", "r", [.command, .shift]) { self.current?.tab?.run(all: true) }
    bind(sql, "ui.stop", ".") { self.current?.stopActive() }
    bind(sql, "query.readStatus") { self.current?.tab?.checkExecutionStatus() }
    sql.divide()
    bind(sql, Shortcuts.refreshView, "r") { self.viewRefreshTarget?() }
    add(sql, "menu.refresh", "r", [.command, .option], command: "ui.refresh") { $0.active?.refresh() }
    sql.divide()
    bind(sql, "ui.explain_2", "e", [.command, .option]) { self.current?.tab?.run(explain: true) }
    add(sql, "menu.queryReport") { w in
      if w.tab?.showSection("classic.profiler") == true { w.focus(.output) }
    }
    add(sql, "menu.autoProfile") { w in
      guard let tab = w.tab else { return }
      tab.toggleProfiling()
      if tab.profileQueries {
        guard tab.mode == "classic.profiler" || tab.showSection("classic.profiler") else { return }
        w.focus(.output)
      }
    }
    sql.divide()
    bind(sql, "ai.copy") { self.current?.tab?.copyAIContext() }
    bind(sql, "ai.import") { self.current?.active?.importAIDraft() }
    sql.divide()
    bind(sql, "ui.format", "f", [.command, .shift]) { self.current?.formatSQL() }
    add(sql, "menu.formatCurrent") { $0.formatSQL(.current) }
    add(sql, "menu.formatSelection") { $0.formatSQL(.selection) }
    add(sql, "menu.formatAll") { $0.formatSQL(.all) }
    sql.divide()
    bind(sql, "ui.find_object", "p") {
      self.current?.active?.focusSearch(.combined)
    }
    bind(sql, "browser.findDatabase", "p", [.option, .command]) {
      self.current?.active?.focusSearch(.databases)
    }
  }

  private func viewMenu(_ view: NSMenu) {
    for (i, name) in MainWindow.paneKeys.enumerated() {
      bind(view, name, String(i + 1), [.command, .shift]) {
        self.current?.togglePane(name)
      }
    }
    view.divide()
    add(view, "menu.focusObjects", "b", [.command, .control]) { $0.focus(.objects) }
    add(view, "menu.focusEditor", "e", [.command, .control]) { $0.focus(.editor) }
    add(view, "menu.focusOutput", "r", [.command, .control]) { $0.focus(.output) }
    view.divide()
    add(view, "menu.toggleResults", "l", [.command, .control]) { w in
      if let tab = w.tab, tab.changeView(!tab.textMode) {
        w.focus(.output)
      }
    }
    add(view, "classic.grid") { $0.tab?.changeView(false) }
    add(view, "classic.text") { $0.tab?.changeView(true) }
    bind(view, "ui.compact_table") {
      Preferences.toggleCompact()
      self.refreshVisibleSettings(2)
    }
    add(view, "ui.inspect_field", "i", [.command, .control]) { $0.tab?.inspect() }
    view.divide()
    let toolbar = view.group("menu.toolbar")
    add(toolbar, "menu.iconsOnly") { $0.nativeBar.displayMode = .iconOnly }
    add(toolbar, "menu.iconsAndText") { $0.nativeBar.displayMode = .iconAndLabel }
    toolbar.addItem(.separator())
    add(toolbar, "menu.customizeToolbar") { $0.nativeBar.runCustomizationPalette(nil) }
    view.divide()
    for (theme, key) in Preferences.themes {
      let item = CommandItem(L(key)) { [weak self] in
        Preferences.chooseTheme(theme)
        self?.refreshVisibleSettings(0)
      }
      item.available = { [weak item] in
        item?.state = Preferences.theme == theme ? .on : .off
        return true
      }
      view.addItem(item)
    }
  }

  private func toolsMenu(_ tools: NSMenu) {
    for report in ServerReport.allCases {
      add(tools, report.rawValue) { $0.active?.manage(report) }
    }
    tools.addItem(.separator())
    for key in ["ui.history", "classic.info"] {
      add(tools, key) { window in
        if window.tab?.showSection(key) == true { window.focus(.output) }
      }
    }
    tools.addItem(.separator())
    add(tools, "menu.fonts") { [weak self] _ in self?.settings.present(5) }
    add(tools, "menu.keys") { [weak self] _ in self?.settings.present(4) }
    add(tools, "menu.language") { [weak self] _ in self?.settings.present(0) }
    tools.addItem(CommandItem(L("settings.mcp"), { [weak self] in self?.settings.present(3) }))
  }

  private func advancedMenu(_ advanced: NSMenu) {
    add(advanced, "menu.builder") { $0.active?.composeQuery() }
    add(advanced, "menu.designer", write: true) { $0.active?.designTable() }
    add(advanced, "menu.dataSearch") { $0.active?.composeQuery(search: true) }
    add(advanced, "menu.relationships") { $0.active?.relationships() }
    add(advanced, "menu.schemaDiff") { $0.compareStructures() }
    advanced.addItem(.separator())
    add(advanced, "ui.compare") { $0.splitCompare() }
    add(advanced, "ui.compare_both_results") { $0.compare() }
    add(advanced, "ui.import_csv") { $0.importCSV() }
  }

  private func transactionsMenu(_ tx: NSMenu) {
    add(tx, "classic.begin", write: true) { w in
      w.transaction(w.tab?.profile.lite == true ? "BEGIN" : "START TRANSACTION")
    }
    add(tx, "classic.commit", write: true) { $0.transaction("COMMIT") }
    add(tx, "classic.rollback", write: true) { $0.transaction("ROLLBACK") }
    tx.divide()
    let save = tx.group("menu.savepoint")
    for (key, verb) in [
      ("menu.spCreate", "SAVEPOINT"), ("menu.spBack", "ROLLBACK TO SAVEPOINT"),
      ("menu.spRemove", "RELEASE SAVEPOINT"),
    ] {
      add(save, key, write: true) { w in
        guard let tab = w.tab else { return }
        let title = L(key).trimmingCharacters(in: CharacterSet(charactersIn: "…."))
        if let name = inputValue(title, detail: tab.profile.str("name") + " · " + tab.dbName,
          placeholder: L("menu.spName"), action: title, symbol: "bookmark", defaultAction: false),
          w.tab === tab, StoredObject.valid(name) {
          w.transaction(verb + " " + SQL.ident(name))
        }
      }
    }
    tx.divide()
    let auto = tx.group("menu.auto")
    for stmt in WorkbenchCommand.autocommit {
      add(auto, stmt) { $0.transaction(stmt) }
    }
    let isolation = tx.group("menu.isolation")
    for level in WorkbenchCommand.isolation {
      add(isolation, level) { $0.transaction("SET SESSION TRANSACTION ISOLATION LEVEL " + level) }
    }
    let extended = tx.group("menu.power")
    for stmt in WorkbenchCommand.extended {
      add(extended, stmt) { $0.transaction(stmt) }
    }
  }

  func menuPaths(_ menu: NSMenu, shortcutsOnly: Bool = false, prefix: String = "") -> [String] {
    var output = [String]()
    for item in menu.items where !item.isSeparatorItem {
      if let child = item.submenu {
        output += menuPaths(
          child, shortcutsOnly: shortcutsOnly, prefix: prefix + child.title + " › ")
        continue
      }
      guard !shortcutsOnly || !item.keyEquivalent.isEmpty else { continue }
      let key = Chord(item).label
      output.append(key + "\t" + prefix + item.title)
    }
    return output
  }
}

extension NSTextView {
  func findAction(_ action: NSTextFinder.Action) {
    let item = NSMenuItem()
    item.tag = action.rawValue
    performTextFinderAction(item)
  }
}

extension Editor {
  func transformSelection(_ mode: String) {
    let s = string as NSString
    let selected = selectedRange()
    let range = selected.length == 0 ? s.lineRange(for: selected) : selected
    let source = s.substring(with: range)
    var out = source
    switch mode {
    case "upper": out = source.uppercased()
    case "lower": out = source.lowercased()
    default:
      out = source.components(separatedBy: "\n").map { line in
        if line.isEmpty { return line }
        if mode == "comment" { return "-- " + line }
        return line.replacingOccurrences(
          of: "^([ \\t]*)--[ \\t]?", with: "$1", options: .regularExpression)
      }.joined(separator: "\n")
    }
    insertText(out, replacementRange: range)
    setSelectedRange(NSRange(location: range.location, length: (out as NSString).length))
  }
}
