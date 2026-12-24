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
  func addWorkbenchMenus(
    file: NSMenu, edit: NSMenu, favorites: NSMenu, database: NSMenu, table: NSMenu, sql: NSMenu,
    view: NSMenu, window: NSMenu, help: NSMenu
  ) {
    guard let main = file.supermenu else { return }
    func group(_ parent: NSMenu, _ key: String, _ before: NSMenu? = nil) -> NSMenu {
      let item = NSMenuItem(title: L(key), action: nil, keyEquivalent: "")
      if let before, let index = parent.items.firstIndex(where: { $0.submenu === before }) {
        parent.insertItem(item, at: index)
      } else {
        parent.addItem(item)
      }
      let m = NSMenu(title: L(key))
      item.submenu = m
      return m
    }
    func add(
      _ menu: NSMenu, _ key: String, _ shortcut: String = "",
      _ flags: NSEvent.ModifierFlags = [.command], mysql: Bool = false, write: Bool = false,
      command: String? = nil, block: @escaping (MainWindow) -> Void
    ) {
      let title =
        key.hasPrefix("ui.") || key.hasPrefix("menu.") || key.hasPrefix("classic.") ? L(key) : key
      let item = CommandItem(
        title,
        { [weak self] in
          if let w = self?.current { block(w) }
        }, key: shortcut, flags: flags)
      item.available = { [weak self, weak item] in
        switch key {
        case "menu.autoProfile":
          item?.state = self?.current?.tab?.profileQueries == true ? .on : .off
        case "menu.iconsOnly", "menu.iconsAndText", "classic.grid", "classic.text":
          item?.state = self?.current?.viewState(key) ?? .off
        default: break
        }
        return self?.current?.permits(command ?? key, mysql: mysql, write: write) == true
      }
      let bindingID = command ?? key
      if bindingID == "ui.indexes" {
        item.keyEquivalent = "i"
        item.keyEquivalentModifierMask = [.command, .shift]
      } else if bindingID == "ui.inspect_field" {
        item.keyEquivalent = "i"
        item.keyEquivalentModifierMask = [.command, .control]
      }
      if key != "menu.refresh" {
        Shortcuts.shared.register(bindingID, item)
      }
      menu.addItem(item)
    }
    file.addItem(.separator())
    add(file, "menu.same", "n", [.command, .shift]) { w in
      if let p = w.active?.profile { w.open(p) }
    }
    add(file, "menu.rename", "l", [.command, .option]) { $0.active?.renameTab() }
    add(file, "menu.saveAs", "s", [.command, .option]) { $0.saveSQL(saveAs: true) }
    let export = group(file, "menu.exportFormat")
    for format in ResultFormat.allCases {
      let key = format == .html ? "h" : format == .xml ? "x" : ""
      add(
        export, format.rawValue + "…", key, [.command, .control],
        command: "export." + format.rawValue
      ) {
        $0.tab?.exportRows(as: format)
      }
    }
    recentSQL = group(file, "menu.recents")
    reloadRecentSQL()
    add(file, "menu.closeAll") { $0.disconnectAll() }
    let session = group(file, "menu.sessions")
    add(session, "menu.saveSession", "s", [.command, .shift]) { $0.saveWorkspace() }
    add(session, "menu.openSession", "o", [.command, .shift]) { $0.restoreWorkspace() }
    edit.addItem(.separator())
    add(edit, "menu.refresh") { $0.active?.refresh() }
    add(edit, "menu.collapse") { $0.active?.tree.collapseItem(nil, collapseChildren: true) }
    add(edit, "menu.next", "g") { $0.tab?.findInOutputOrEditor(next: true) }
    add(edit, "menu.replace", "f", [.command, .option]) {
      $0.tab?.editor.findAction(.showReplaceInterface)
    }
    add(edit, "menu.goto", "l") { $0.tab?.editor.goToLine() }
    add(edit, "menu.insertfile") { $0.insertFile() }
    add(edit, "menu.copyNormalized", "c", [.command, .shift, .option]) { $0.tab?.copyNormalized() }
    add(sql, "menu.formatCurrent") { $0.formatSQL(.current) }
    add(sql, "menu.formatSelection") { $0.formatSQL(.selection) }
    add(sql, "menu.formatAll") { $0.formatSQL(.all) }
    add(sql, "menu.queryReport") { w in
      w.tab?.showSection("classic.profiler")
      w.focus(.output)
    }
    add(sql, "menu.autoProfile") { w in
      guard let tab = w.tab else { return }
      tab.toggleProfiling()
      if tab.profileQueries {
        if tab.mode != "classic.profiler" { tab.showSection("classic.profiler") }
        w.focus(.output)
      }
    }
    add(sql, "menu.explainExtended", mysql: true) { $0.tab?.run(extended: true) }
    add(edit, "menu.upper") { $0.tab?.editor.transformSelection("upper") }
    add(edit, "menu.lower") { $0.tab?.editor.transformSelection("lower") }
    add(edit, "menu.comment", "/") { $0.tab?.editor.transformSelection("comment") }
    add(edit, "menu.uncomment", "/", [.command, .shift]) {
      $0.tab?.editor.transformSelection("uncomment")
    }
    add(edit, "menu.prevTab", "[", [.command, .shift]) { $0.active?.shift(-1) }
    add(edit, "menu.nextTab", "]", [.command, .shift]) { $0.active?.shift(1) }
    add(favorites, "menu.addFavorite") { _ = $0.addFavorite() }
    add(favorites, "menu.pickFavorite") { $0.favorites(preferInsert: true) }
    add(favorites, "menu.organize") { $0.favorites() }
    add(favorites, "menu.refreshFavorites") { [weak self] _ in self?.favoriteCommands.reload() }
    favoriteCommands.menu = favorites
    favorites.delegate = favoriteCommands
    database.addItem(.separator())
    for action in DatabaseAction.allCases {
      add(database, action.key, mysql: true, write: true) { $0.active?.databaseAction(action) }
    }
    add(database, "ui.create_table", write: true) { $0.active?.tableTools(6) }
    add(database, L("schema.export"), "s", [.command, .option, .shift], command: "schema.export") {
      $0.active?.exportSchema()
    }
    table.addItem(.separator())
    let statements = group(table, "menu.sql")
    let templates = group(edit, "menu.templates")
    for word in ["SELECT", "INSERT", "UPDATE", "DELETE"] {
      for menu in [statements, templates] { add(menu, word) { $0.active?.template(word) } }
    }
    add(table, "menu.stickyTab") { $0.active?.openSelected(separate: true) }
    add(table, "menu.alterTable", mysql: true, write: true) { $0.active?.showStructure(5) }
    let fields = group(table, "menu.columns")
    for (i, key) in Workspace.tableToolKeys.enumerated() {
      add(i < 5 || (7...9).contains(i) ? fields : table, key, write: (6...9).contains(i)) {
        $0.active?.tableTools(i)
      }
    }
    for key in [
      "menu.duplicate", "menu.renameTable", "menu.emptyTable", "menu.dropTable", "menu.check",
    ] {
      add(table, key, write: key != "menu.check") { $0.active?.tableAction(key) }
    }
    let objects = group(main, "menu.objects", sql)
    for type in StoredObject.Kind.allCases {
      let menu = group(objects, type.key)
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
    let tools = group(main, "menu.tools", window)
    for (key, sql) in [
      ("menu.variables", "SHOW VARIABLES"),
      ("menu.process", "SHOW FULL PROCESSLIST"),
      ("menu.profile", "SHOW STATUS"),
    ] {
      add(tools, key, mysql: true) { window in
        guard let workspace = window.active else { return }
        workspace.newTab(sql: sql, title: L(key))
        workspace.current?.runSQL(sql, origin: .editor)
      }
    }
    add(tools, "menu.engine") { w in
      w.active?.readStatement(
        w.active?.profile.lite == true ? "SELECT sqlite_version()" : "SELECT VERSION()",
        label: L("menu.engine"))
    }
    for key in ["ui.history", "classic.info"] {
      add(tools, key) { window in
        window.tab?.showSection(key)
        window.focus(.output)
      }
    }
    tools.addItem(.separator())
    add(tools, "menu.fonts") { [weak self] _ in self?.settings.present(5) }
    add(tools, "menu.keys") { [weak self] _ in self?.settings.present(4) }
    add(tools, "menu.language") { [weak self] _ in self?.settings.present(0) }
    tools.addItem(CommandItem(L("settings.mcp"), { [weak self] in self?.settings.present(3) }))
    tools.addItem(
      CommandItem(L("settings.title") + "…", { [weak self] in self?.settings.present(0) }))
    let advanced = group(main, "menu.power", window)
    for destination in [file, advanced] {
      destination.addItem(.separator())
      add(destination, "menu.builder") { $0.active?.composeQuery() }
      add(destination, "menu.designer", write: true) { $0.active?.designTable() }
      add(destination, "menu.dataSearch") { $0.active?.composeQuery(search: true) }
    }
    add(advanced, "menu.relationships") { $0.active?.relationships() }
    add(database, "menu.relationships") { $0.active?.relationships() }
    add(advanced, "menu.schemaDiff") { $0.compareStructures() }
    advanced.addItem(.separator())
    add(advanced, "ui.compare") { $0.splitCompare() }
    add(advanced, "ui.compare_both_results") { $0.compare() }
    add(advanced, "ui.import_csv") { $0.importCSV() }
    let tx = group(main, "menu.transactions", window)
    let auto = group(tx, "menu.auto")
    for v in ["0", "1"] {
      let stmt = "SET SESSION autocommit = " + v
      add(auto, stmt, mysql: true, write: true) { $0.transaction(stmt) }
    }
    let isolation = group(tx, "menu.isolation")
    for level in ["READ COMMITTED", "REPEATABLE READ", "READ UNCOMMITTED", "SERIALIZABLE"] {
      add(isolation, level, mysql: true, write: true) {
        $0.transaction("SET SESSION TRANSACTION ISOLATION LEVEL " + level)
      }
    }
    add(tx, "classic.begin", write: true) { w in
      w.transaction(w.tab?.profile.lite == true ? "BEGIN" : "START TRANSACTION")
    }
    add(tx, "classic.commit", write: true) { $0.transaction("COMMIT") }
    add(tx, "classic.rollback", write: true) { $0.transaction("ROLLBACK") }
    let extended = group(tx, "menu.power")
    for verb in ["START TRANSACTION", "COMMIT", "ROLLBACK"] {
      let suffixes =
        verb == "START TRANSACTION"
        ? [
          "READ ONLY", "READ WRITE", "WITH CONSISTENT SNAPSHOT, READ ONLY",
          "WITH CONSISTENT SNAPSHOT, READ WRITE",
        ] : ["AND CHAIN", "AND NO CHAIN", "RELEASE", "NO RELEASE"]
      for suffix in suffixes {
        let stmt = verb + " " + suffix
        add(extended, stmt, mysql: true, write: true) { $0.transaction(stmt) }
      }
    }
    let save = group(tx, "menu.savepoint")
    for (key, verb) in [
      ("menu.spCreate", "SAVEPOINT"), ("menu.spBack", "ROLLBACK TO SAVEPOINT"),
      ("menu.spRemove", "RELEASE SAVEPOINT"),
    ] {
      add(save, key, write: true) { w in
        guard let tab = w.tab else { return }
        let title = L(key).trimmingCharacters(in: CharacterSet(charactersIn: "…."))
        if let name = inputValue(title, detail: tab.profile.str("name") + "  ·  " + tab.dbName,
          placeholder: L("menu.spName"), action: title, symbol: "bookmark", defaultAction: false),
          w.tab === tab, StoredObject.valid(name) {
          w.transaction(verb + " " + SQL.ident(name))
        }
      }
    }
    view.addItem(.separator())
    let toolbar = group(view, "menu.toolbar")
    add(toolbar, "menu.iconsOnly") { $0.nativeBar.displayMode = .iconOnly }
    add(toolbar, "menu.iconsAndText") { $0.nativeBar.displayMode = .iconAndLabel }
    toolbar.addItem(.separator())
    add(toolbar, "menu.customizeToolbar") { $0.nativeBar.runCustomizationPalette(nil) }
    let focus = group(view, "menu.focus")
    add(focus, "menu.focusObjects", "b", [.command, .control]) { $0.focus(.objects) }
    add(focus, "menu.focusEditor", "e", [.command, .control]) { $0.focus(.editor) }
    add(focus, "menu.focusOutput", "r", [.command, .control]) { $0.focus(.output) }
    add(view, "menu.toggleResults", "l", [.command, .control]) { w in
      if let tab = w.tab {
        tab.changeView(!tab.textMode)
        w.focus(.output)
      }
    }
    add(view, "classic.grid") { $0.tab?.changeView(false) }
    add(view, "classic.text") { $0.tab?.changeView(true) }
    add(view, "ui.inspect_field") { $0.tab?.inspect() }
    help.addItem(
      CommandItem(
        L("menu.help"),
        { [weak self] in
          self?.settings.present(4)
        }))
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

extension Editor {
  func findAction(_ action: NSTextFinder.Action) {
    let item = NSMenuItem()
    item.tag = action.rawValue
    performTextFinderAction(item)
  }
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
