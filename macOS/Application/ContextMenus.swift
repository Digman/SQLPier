import AppKit

extension NSMenu {
  func entry(
    _ key: String, _ symbol: String = "", _ enabled: Bool = true,
    args: [String: String] = [:], _ action: @escaping () -> Void
  ) {
    let item = CommandItem(L(key, args), action)
    item.identifier = NSUserInterfaceItemIdentifier(key)
    item.available = { enabled }
    item.isEnabled = enabled
    switch key {
    case "gridEdit.saveRow": Shortcuts.shared.describe(item, as: "ui.save_sql_2", contextual: true)
    case "ui.edit_cell":
      item.useHint("\r", [], additional: [.function(2)])
    case "gridEdit.cancel": item.useHint("\u{1b}", [])
    case "ui.copy_selection": item.useHint("c", .command)
    case "ui.paste_tsv": item.useHint("v", .command)
    case "ui.select_all": item.useHint("a", .command)
    default: Shortcuts.shared.describe(item, as: key, contextual: true)
    }
    if !symbol.isEmpty {
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.title)
    }
    addItem(item)
  }
  /// NSMenu can track while a metadata or page request completes. The same
  /// check is applied to submenus and to invocation, including programmatic use.
  func requireTarget(_ matches: @escaping () -> Bool) {
    for item in items {
      if let child = item.submenu { child.requireTarget(matches) }
      if let action = item as? CommandItem {
        let wasAvailable = action.available
        action.available = { matches() && wasAvailable?() != false }
      }
    }
  }

  /// Retain target-specific constraints and recheck the live command before dispatch.
  func applyCommandState(_ owner: MainWindow?, from start: Int = 0) {
    for item in items.dropFirst(start) {
      guard let action = item as? CommandItem, let key = action.identifier?.rawValue else { continue }
      let original = action.available
      action.available = { [weak owner] in original?() != false && owner?.permits(key) == true }
      action.isEnabled = action.available?() == true
    }
  }

  func group(_ key: String, args: [String: String] = [:]) -> NSMenu {
    let item = NSMenuItem(title: L(key, args), action: nil, keyEquivalent: "")
    item.identifier = NSUserInterfaceItemIdentifier(key)
    let group = NSMenu(title: item.title)
    addItem(item)
    item.submenu = group
    return group
  }
  func divide() { if items.last?.isSeparatorItem == false { addItem(.separator()) } }
}

extension MainWindow {
  func saveQuickConnection(_ ws: Workspace) {
    guard ws.profile.isQuick, workspaces.contains(where: { $0 === ws }),
      window?.attachedSheet == nil, !reopening else { return }
    chooseConnection()
    guard let chooser else { return }
    chooser.startDraft(in: "")
    chooser.showEditor(ws.profile, path: ws.profile.str("sqlite"), copy: true)
    if !profiles.contains(where: { $0.str("name") == ws.profile.str("name") }) {
      chooser.editor?.name.stringValue = ws.profile.str("name")
    }
    chooser.editor?.update(L("quick.saveHint"))
    chooser.hostWindow.makeFirstResponder(chooser.editor?.name)
  }

  func connectionMenu(_ ws: Workspace) -> NSMenu {
    let m = NSMenu()
    let p = ws.profile
    m.entry("ui.new_query", "plus") { [weak self, weak ws] in
      if let ws {
        self?.activate(ws)
        ws.newTab()
      }
    }
    if let left = active, ws !== left, peer == nil {
      m.entry("split.beside", "rectangle.split.2x1") { [weak self, weak left, weak ws] in
        guard let left, let ws else { return }
        self?.showPair(left, ws)
      }
    } else if peer != nil, ws === active || ws === peer {
      m.entry("split.exit", "rectangle") { [weak self, weak ws] in
        if let ws { self?.activate(ws) }
      }
    }
    m.entry("menu.same", "plus.rectangle.on.rectangle") { [weak self, weak ws] in
      self?.open(p, binding: ws?.connectionOwner)
    }
    m.entry("ui.open_connection_in_new_window", "macwindow.badge.plus") { [weak ws] in
      (NSApp.delegate as? App)?.makeWindow()?.open(p, binding: ws?.connectionOwner)
    }
    m.divide()
    if p.isQuick {
      m.entry("quick.saveAs", "plus.square") { [weak self, weak ws] in
        if let ws { self?.saveQuickConnection(ws) }
      }
    } else if p.str("id") != "demo" {
      m.entry("start.reconnect", "arrow.clockwise") { [weak self, weak ws] in
        if let ws { self?.reconnectWorkspace(ws) }
      }
      m.entry("profiles.edit", "pencil") { [weak self] in
        self?.reloadProfiles { [weak self] in self?.chooseConnection(p.str("id")) }
      }
      m.entry("profiles.copy", "doc.on.doc") { [weak self] in
        self?.reloadProfiles { [weak self] in
          self?.chooseConnection(p.str("id"))
          self?.chooser?.duplicate(p)
        }
      }
    }
    if !p.lite {
      m.entry("menu.databaseCopy", "square.on.square") { [weak self, weak ws] in
        guard let self, let ws else { return }
        self.activate(ws)
        ws.openDatabaseCopy(database: "")
      }
    }
    m.entry("ctx.copyName") { clipboard(p.str("name")) }
    if let i = workspaces.firstIndex(where: { $0 === ws }), workspaces.count > 1 {
      let moves = [(-1, "ctx.before"), (1, "ctx.after")].filter { workspaces.indices.contains(i + $0.0) }
      let move = moves.count > 1 ? m.group("ctx.move") : m
      for (delta, key) in moves {
        move.entry(key, delta < 0 ? "arrow.left" : "arrow.right") { [weak self, weak ws] in
          guard let self, let ws, self.workspaces.indices.contains(i + delta),
            self.workspaces.indices.contains(i), self.workspaces[i] === ws else { return }
          self.workspaces.swapAt(i, i + delta)
          self.tabs()
        }
      }
    }
    m.divide()
    m.entry("ui.disconnect", "power", !ws.tabs.contains(where: { $0.running })) {
      [weak self, weak ws] in
      if let ws {
        self?.activate(ws)
        self?.disconnect()
      }
    }
    if workspaces.count > 1 {
      m.entry("menu.closeAll") { [weak self] in self?.disconnectAll() }
    }
    m.requireTarget { [weak self, weak ws] in
      guard let self, let ws else { return false }
      return self.window?.attachedSheet == nil && self.workspaces.contains { $0 === ws }
    }
    return m
  }
}

extension Workspace {
  func tabMenu(_ tab: QueryPane) -> NSMenu {
    guard let item = page(for: tab) else { return NSMenu() }
    return pageMenu(item)
  }
  func objectMenu(_ node: Node?, picker: Bool = false) -> NSMenu {
    let m = NSMenu()
    let readOnly = profile.flag("readonly")
    let write = !readOnly && current?.running != true
    let db = database
    let revision = refreshID
    let origin = current
    let selection = origin?.editor.selectedRanges
    let edits = origin?.editRevision
    let kind = node?.kind
    let matches: () -> Bool = { [weak self, weak origin] in
      guard let self, self.current === origin, self.owner?.active === self,
        origin?.editor.selectedRanges == selection, origin?.editRevision == edits,
        self.refreshID == revision, self.database.utf8.elementsEqual(db.utf8),
        self.window?.attachedSheet == nil
      else { return false }
      guard let node else { return true }
      if picker { return self.selectedDB === node && node.kind == "database" }
      return (kind == "pending" || kind == node.kind) && self.tree.selectedRow >= 0
        && self.tree.item(atRow: self.tree.selectedRow) as? Node === node
    }
    func action(
      _ key: String, _ symbol: String = "", _ enabled: Bool = true, in group: NSMenu? = nil,
      _ work: @escaping (Workspace) -> Void
    ) {
      (group ?? m).entry(key, symbol, enabled) { [weak self] in
        guard let self else { return }
        if let node {
          guard
            picker
              ? self.selectedDB === node
              : self.tree.item(atRow: self.tree.selectedRow) as? Node === node
          else { return }
        }
        work(self)
      }
    }
    if let node {
      let name = SQL.ident(node.title)
      func copyName(_ symbol: String = "") {
        action("ctx.copyName", symbol, node.copyableName != nil) { $0.tree.copyName(of: node) }
        if !picker { m.items.last?.useHint("c", .command) }
      }
      if !picker,
        ["server", "database", "group", "category", "fields", "indexes"].contains(node.kind),
        tree.isExpandable(node)
      {
        let expanded = tree.isItemExpanded(node)
        action(
          expanded ? "catalog.collapse" : "catalog.expand", expanded ? "chevron.up" : "chevron.down"
        ) {
          $0.toggleGroup(node)
        }
        m.divide()
      }
      func addConnectionActions() {
        action("ui.new_query", "plus") { $0.newTab() }
        if profile.isQuick {
          action("quick.saveAs", "plus.square") { ws in ws.owner?.saveQuickConnection(ws) }
        } else {
          action("profiles.edit", "pencil", profile.str("id") != "demo") { ws in
            ws.owner?.chooseConnection(ws.profile.str("id"))
          }
        }
        if !profile.lite && !readOnly {
          action("menu.makeDB", "cylinder.split.1x2", write) { $0.databaseAction(.create) }
        }
      }
      func addColumn() {
        action("ui.add_column", "plus", write) { $0.tableTools(.addColumn) }
      }
      switch node.kind {
      case "server":
        addConnectionActions()
        if !profile.lite {
          action("menu.databaseCopy", "square.on.square") { $0.openDatabaseCopy(database: "") }
        }
      case "database":
        let currentDB = SQL.sameName(node.title, database)
        if picker {
          addConnectionActions()
          m.divide()
        } else if !currentDB || !search.stringValue.isEmpty {
          action("ctx.use", "cylinder.split.1x2") { $0.useDatabase(node.title) }
        }
        action("menu.relationships", "point.3.connected.trianglepath.dotted", currentDB) {
          $0.relationships()
        }
        action("schema.export", "doc.text", currentDB && canExportSchema) {
          guard SQL.sameName(node.title, $0.database) else { return }
          $0.exportSchema()
        }
        if !profile.lite {
          action("menu.databaseCopy", "square.on.square") { $0.openDatabaseCopy(database: node.title) }
        }
        if !readOnly { action("ui.create_table", "plus", write && currentDB) { $0.designTable() } }
        copyName("doc.on.doc")
        if !profile.lite && !readOnly {
          if !picker {
            action("menu.makeDB", "cylinder.split.1x2", write) { $0.databaseAction(.create) }
          }
          action("menu.alterDB", "slider.horizontal.3", write && currentDB) {
            $0.databaseAction(.alter, target: node.title)
          }
          action("menu.dropDB", "trash", write && currentDB) {
            $0.databaseAction(.drop, target: node.title)
          }
        }
      case "pending":
        // Allow both tables and views to be inspected before the full type scan.
        // A delayed lookup may complete after selection or tab changes.
        func inspect(_ key: String, _ icon: String, _ work: @escaping (Workspace) -> Void) {
          action(key, icon) { ws in
            if node.kind == "pending" {
              ws.directory?.resolve(node) { [weak ws] in
                if let ws, matches(), ws.selected === node { work(ws) }
              }
            } else if ws.selected === node {
              work(ws)
            }
          }
        }
        inspect("ui.browse", "tablecells") { $0.browseSelection() }
        inspect("ctx.count", "number") { $0.counts.exact() }
        inspect("menu.tablePreview", "plus.rectangle") { $0.openSelected(separate: true) }
        inspect("structure.open", "list.bullet.rectangle") { $0.showStructure() }
        inspect("object.copy", "doc.on.doc") { $0.copyDefinition() }
        inspect("menu.schemaDiff", "rectangle.split.2x1") { $0.owner?.compareStructures() }
        m.divide()
        copyName("doc.on.doc")
        action("ctx.copyFull", "doc.on.doc") { ws in
          clipboard(SQL.qualified(ws.database, node.title))
        }
      case "table", "view":
        let table = node.kind == "table"
        let target = SQL.qualified(database, node.title)
        action("ui.browse", "tablecells", canBrowseSelection) { $0.browseSelection() }
        action("menu.tablePreview", "plus.rectangle") { $0.openSelected(separate: true) }
        let counting = counts.counting(node)
        action(counting ? "counts.cancel" : "ctx.count", counting ? "stop.circle" : "number") { ws in
          guard ws.tableNode === node, counting == ws.counts.counting(node) else { return }
          if counting { ws.counts.cancel() } else { ws.counts.exact() }
        }
        m.divide()
        action("structure.open", "list.bullet.rectangle") { $0.showStructure() }
        if table {
          action("ui.indexes", "list.number") { $0.showStructure(1) }
          action("structure.show", "doc.text") { $0.showStructure(4) }
        } else {
          action("object.show", "doc.text") { $0.presentObject(.view, mode: .source) }
        }
        action(table ? "structure.copy" : "object.copy", "doc.on.doc") { $0.copyDefinition() }
        m.divide()
        copyName()
        action("ctx.copyFull") { _ in clipboard(target) }
        if current?.acceptsEditorCommands == true {
          action("ctx.insert") { ws in
            guard let tab = ws.current, tab.acceptsEditorCommands else { return }
            tab.editor.insertText(target, replacementRange: tab.editor.selectedRange())
          }
        }
        m.divide()
        let generate = m.group("menu.sql")
        for word in ["SELECT", "INSERT", "UPDATE", "DELETE"] where word == "SELECT" || (table && !readOnly) {
          action(word, "", word == "SELECT" || write, in: generate) { $0.template(word) }
        }
        generate.divide()
        action("menu.builder", "square.and.pencil", in: generate) { $0.composeQuery() }
        action("menu.dataSearch", "magnifyingglass", in: generate) { $0.composeQuery(search: true) }
        generate.applyCommandState(owner)
        let tools = table ? m.group("ui.table_tools") : m
        if table && !profile.lite {
          action("options.title", "slider.horizontal.3", in: tools) { $0.showStructure(TableSections.optionsPage) }
        }
        if table {
          action("menu.relationships", "point.3.connected.trianglepath.dotted", in: tools) { $0.relationships() }
        }
        action("menu.schemaDiff", "rectangle.split.2x1", in: tools) { $0.owner?.compareStructures() }
        if table && !profile.lite {
          action("menu.copyToDatabase", "square.on.square", in: tools) {
            $0.openDatabaseCopy(database: db, table: node.title)
          }
        }
        if table && !profile.lite && !readOnly {
          tools.divide()
          action("menu.check", "", write, in: tools) { $0.tableAction("menu.check") }
        }
        if table { tools.applyCommandState(owner) }
        action("menu.refresh", "arrow.clockwise") { $0.refresh() }
        if !readOnly {
          m.divide()
          if table {
            addColumn()
            action("ui.create_index", "", write) { $0.tableTools(.createIndex) }
            action("menu.renameTable", "pencil", write) { $0.tableAction("menu.renameTable") }
            let manage = m.group("ctx.manageTable")
            action("object.addTrigger", "bolt", write, in: manage) { $0.objectDraft("CREATE", "TRIGGER") }
            action("menu.duplicate", "plus.square.on.square", write, in: manage) { $0.tableAction("menu.duplicate") }
            manage.divide()
            for key in ["menu.emptyTable", "menu.dropTable"] {
              action(key, "", write, in: manage) { $0.tableAction(key) }
            }
            manage.applyCommandState(owner)
          } else {
            action("object.alter", "pencil", write) { $0.presentObject(.view, mode: .alter) }
            action("object.rename", "character.cursor.ibeam", write) { $0.presentObject(.view, mode: .rename) }
            m.divide()
            action("menu.drop", "trash", write) { $0.draft("DROP VIEW " + target + ";") }
          }
        }
      case "fields", "column", "indexes":
        let index = node.kind == "indexes"
        if !readOnly && shape?.view == false {
          if !index { addColumn() }
          action("ui.create_index", index ? "plus" : "list.number", write) {
            $0.showStructure(1, adding: true, preselect: node.kind == "column" ? node.title : nil)
          }
        }
        action(index ? "ui.indexes" : "structure.open", "list.bullet") {
          $0.showStructure(index ? 1 : 0, preselect: node.kind == "column" ? node.title : nil)
        }
        action("structure.copy", "doc.on.doc") { $0.copyDefinition() }
        if node.kind == "column" {
          copyName()
          action("ctx.insert", "", current?.acceptsEditorCommands == true) { ws in
            guard let tab = ws.current, tab.acceptsEditorCommands else { return }
            tab.editor.insertText(name, replacementRange: tab.editor.selectedRange())
          }
          if !readOnly, let shape, !shape.view {
            action("structure.rename", "pencil", write) { ws in
              ws.presentStructure(shape, preselect: node.title, renameColumn: true)
            }
            action("structure.remove", "", write) { ws in
              ws.checkColumn(node, in: shape, valid: matches) { result in
                switch result {
                case .success(let checked): checked.target.submit(checked.change)
                case .failure(let error): notice(error.localizedDescription)
                }
              }
            }
          }
        }
      case "group":
        guard !readOnly else { break }
        if node.title != L("ui.views") {
          action("ui.create_table", "plus", write) { $0.designTable() }
        }
        if node.title != L("ui.tables") {
          action("menu.create", "plus", write) { $0.objectDraft("CREATE", "VIEW") }
        }
      case "asset":
        copyName("doc.on.doc")
        if let parent = tree.parent(forItem: node) as? Node {
          if parent.kind == "indexes" {
            action("ui.indexes") { $0.showStructure(1, preselect: node.title) }
          } else if let kind = objectKind(parent), let type = StoredObject.Kind(rawValue: kind) {
            action("ctx.copyFull", "doc.on.doc") { ws in
              clipboard(SQL.qualified(ws.database, node.title))
            }
            m.divide()
            action("object.show", "doc.text") { $0.presentObject(type, mode: .source) }
            action("ctx.details", "info.circle") { ws in ws.readAsset(node.title, kind) }
            guard !readOnly else { break }
            action("object.alter", "pencil", write) { $0.presentObject(type, mode: .alter) }
            if type.canRename {
              action("object.rename", "character.cursor.ibeam", write) {
                $0.presentObject(type, mode: .rename)
              }
            }
            m.divide()
            action("menu.drop", "", write) {
              $0.draft("DROP " + kind + " " + SQL.qualified($0.database, node.title) + ";")
            }
          }
        }
      case "more":
        action("catalog.next", "plus.circle") { $0.moreObjects(node) }
      case "category":
        if !readOnly, let kind = objectKind(node) {
          action("menu.create", "plus", write) { $0.objectDraft("CREATE", kind) }
        }
      default: break
      }
    } else if !readOnly && !database.isEmpty {
      action("ui.create_table", "plus", write) { $0.designTable() }
    }
    if kind != "table" && kind != "view" {
      m.divide()
      action("menu.refresh", "arrow.clockwise") { $0.refresh() }
      if !picker && [nil, "server", "database", "group", "category"].contains(kind) {
        action("menu.collapse", "arrow.up.left.and.arrow.down.right") {
          $0.tree.collapseItem(nil, collapseChildren: true)
        }
      }
    }
    if kind != "pending" { m.applyCommandState(owner) }
    m.requireTarget(matches)
    return m
  }
  func objectKind(_ n: Node) -> String? {
    [
      "ui.triggers": "TRIGGER", "classic.events": "EVENT", "classic.methods": "PROCEDURE",
      "classic.functions": "FUNCTION",
    ][n.detail]
  }
  func readAsset(_ name: String, _ kind: String) {
    let lit = SQL.literal(name, lite: profile.lite)
    let db = SQL.literal(database, lite: profile.lite)
    let sql: String
    if profile.lite {
      sql = "SELECT sql FROM sqlite_schema WHERE type='trigger' AND name=" + lit
    } else if kind == "TRIGGER" {
      sql =
        "SELECT * FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=" + db
        + " AND TRIGGER_NAME=" + lit
    } else if kind == "EVENT" {
      sql =
        "SELECT * FROM information_schema.`EVENTS` WHERE EVENT_SCHEMA=" + db + " AND EVENT_NAME="
        + lit
    } else {
      sql =
        "SELECT * FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA=" + db
        + " AND ROUTINE_NAME=" + lit + " AND ROUTINE_TYPE='" + kind + "'"
    }
    readStatement(sql, label: name)
  }
}

extension QueryPane {
  func editorMenu(_ m: NSMenu) -> NSMenu {
    let start = m.items.count
    m.divide()
    m.entry("ui.run_selection_or_current", "play.fill", canRunEditor) { [weak self] in self?.run() }
    m.entry("ui.run_all_2", "forward.end.fill", canRunEditor) { [weak self] in self?.run(all: true)
    }
    m.entry("ui.explain_2", "chart.bar", canRunEditor) { [weak self] in self?.run(explain: true) }
    if canStop { m.entry("ui.stop", "stop.fill") { [weak self] in self?.stop() } }
    m.divide()
    m.entry("ai.copy", "doc.on.doc", !editor.string.isEmpty) { [weak self] in self?.copyAIContext() }
    m.entry("ai.import", "doc.badge.plus") { [weak self] in self?.workspace?.importAIDraft() }
    m.divide()
    m.entry("ui.format", "text.alignleft") { [weak self] in self?.workspace?.owner?.formatSQL() }
    m.entry("ui.complete") { [weak self] in self?.editor.complete(nil) }
    let assist = m.group("editor.assist")
    assist.entry("menu.formatAll", "text.justify.left") { [weak self] in
      self?.workspace?.owner?.formatSQL(.all)
    }
    if editor.selectedRange().length > 0 {
      assist.entry("menu.copyNormalized", "doc.on.doc") { [weak self] in self?.copyNormalized() }
    }
    for (title, command) in [
      ("menu.comment", "comment"), ("menu.uncomment", "uncomment"), ("menu.upper", "upper"),
      ("menu.lower", "lower"),
    ] {
      assist.entry(title) { [weak self] in self?.editor.transformSelection(command) }
    }
    assist.applyCommandState(workspace?.owner)
    assist.divide()
    editor.assistMenu(assist)
    m.divide()
    let favorites = m.group("menu.favorites")
    favorites.entry("menu.addFavorite", "star", !editor.string.isEmpty) { [weak self] in
      _ = self?.workspace?.owner?.addFavorite()
    }
    favorites.entry("menu.pickFavorite", "star.leadinghalf.filled") { [weak self] in
      self?.workspace?.owner?.favorites(preferInsert: true)
    }
    favorites.applyCommandState(workspace?.owner)
    m.entry("ui.query_history", "clock", hasQueryHistory) { [weak self] in self?.pickHistory() }
    m.applyCommandState(workspace?.owner, from: start)
    let selection = editor.selectedRanges
    let edits = editRevision
    m.requireTarget { [weak self] in
      guard let self, let workspace = self.workspace, self.editRevision == edits,
        self.editor.selectedRanges == selection
      else { return false }
      return workspace.current === self && workspace.owner?.active === workspace
        && self.window?.attachedSheet == nil
    }
    return m
  }
  func rowMenu(_ row: Int, _ column: Int, rowHeader: Bool = false) -> NSMenu {
    let m = NSMenu()
    guard canUseGrid, cols.indices.contains(column) else { return m }
    if gridEditing.visible {
      gridEditing.addMenu(m, row: row, column: column, header: rowHeader)
    }
    guard display.indices.contains(row) else {
      requireCurrentGrid(m)
      return m
    }
    m.divide()
    let snapshot = generation
    if !rowHeader {
      m.entry("ui.inspect_field", "sidebar.right") { [weak self] in
        guard let self, self.generation == snapshot else { return }
        self.inspect(row: row, column: column)
      }
    }
    let width = grid.cellColumns.count
    let block =
      !rowHeader && width > 0 && width < cols.count && (width > 1 || grid.numberOfSelectedRows > 1)
    let formattedScope: GridTransfer.Scope = block && grid.explicitRange ? .selection : .rows
    let more = m.addGridCopies(
      selected: grid.numberOfSelectedRows, visible: display.count,
      block: block, cell: !rowHeader,
      singleCell: !rowHeader && width == 1 && grid.numberOfSelectedRows == 1 && cols.count > 1,
      formatted: { [weak self] kind in
        if kind == .markdown { self?.copyMarkdownTable() }
        else { self?.copyFormattedResult(kind, scope: formattedScope) }
      }
    ) { [weak self] operation in
      self?.copyGrid(operation, row: row, column: column)
    }
    if let item = m.items.first(where: { $0.identifier?.rawValue == "grid.copyMarkdown" }) as? CommandItem {
      item.isEnabled = canCopyMarkdown
      item.available = { [weak self] in self?.canCopyMarkdown == true }
    }
    m.entry("grid.markdownReport", "doc.on.clipboard", canCopyMarkdownReport) { [weak self] in
      self?.copyMarkdownReport()
    }
    let single = grid.numberOfSelectedRows == 1
    let actions = [(5, "ui.copy_insert"), (6, "ui.copy_update"), (7, "ui.copy_in_list")].filter {
      (!rowHeader || $0.0 != 7) && allowsRowAction($0.0, column: column)
    }
    func addRowActions(_ actions: [(Int, String)], to menu: NSMenu) {
      for (index, key) in actions {
        if key == "ui.delete_selected_rows" { menu.divide() }
        menu.entry(key) { [weak self] in
          guard let self, self.allowsRowAction(index, column: column) else { return }
          self.editRows(index, at: column)
        }
      }
    }
    if !actions.isEmpty {
      more.divide()
      addRowActions(actions, to: more)
    }
    if resultTruncated { more.divide() }
    addCompleteResult(resultTruncated ? more : m)
    m.divide()
    if !gridEditing.pending {
      if !rowHeader { addColumnActions(m, row: row, column: column) }
      addPageResets(m)
    }
    m.entry("ui.export_results", "square.and.arrow.up") { [weak self] in self?.exportRows() }
    if allowsRowAction(8, column: column) {
      m.divide()
      m.entry(single ? "row.edit" : "row.batch", "rectangle.and.pencil.and.ellipsis") {
        [weak self] in
        guard let self, self.allowsRowAction(8, column: column) else { return }
        self.editRows(8, at: column)
      }
    }
    if !rowHeader && (!gridEditing.visible || !single) {
      let quick = quickModes(column)
      if !quick.isEmpty {
        let group = m.group("row.setColumn", args: [
          "name": cols[column], "n": String(grid.numberOfSelectedRows),
        ])
        let choices: [(RowMutation.Mode, String)] = [
          (.null, "row.setNull"), (.text, "row.setEmpty"), (.emptyBytes, "row.setEmptyBytes"),
          (.databaseDefault, "row.resetDefault"),
        ]
        for (mode, key) in choices where quick.contains(mode) {
          group.entry(key) { [weak self] in self?.presetRow(mode, column: column) }
        }
      }
    }
    let edits = [(0, "ui.edit_cell"), (1, "ui.insert_row"), (2, "ui.duplicate_row"),
      (4, "ui.paste_tsv"), (3, "ui.delete_selected_rows")].filter { i, _ in
        (!gridEditing.visible || i == 4) && (i != 0 || (single && !rowHeader))
          && allowsRowAction(i, column: column)
      }
    if !edits.isEmpty {
      addRowActions(edits, to: edits.count == 1 ? m : m.group("ui.row_actions"))
    }
    requireCurrentGrid(m)
    return m
  }

  func pageMenu() -> NSMenu? {
    guard canUseGrid else { return nil }
    let menu = NSMenu()
    if gridEditing.visible { gridEditing.addMenu(menu, row: -1, column: 0, header: true) }
    if !display.isEmpty {
      menu.entry("ui.select_all", "checklist") { [weak self] in
        self?.grid.clearBlock()
        self?.grid.selectAll(nil)
      }
    }
    if !gridEditing.pending { addPageResets(menu) }
    addCompleteResult(menu)
    menu.entry("ui.export_results", "square.and.arrow.up") { [weak self] in self?.exportRows() }
    requireCurrentGrid(menu)
    return menu
  }

  private func addPageResets(_ m: NSMenu) {
    if columnFilter != nil || !filter.stringValue.isEmpty {
      m.entry("grid.clearAll", "line.3.horizontal.decrease.circle") { [weak self] in
        self?.columnFilter = nil
        self?.filter.stringValue = ""
        self?.applyFilter()
      }
    }
    if sortIndex != nil || cacheOrder != nil {
      m.entry("grid.resetSort", "arrow.uturn.backward") { [weak self] in
        self?.sortPage(column: nil, ascending: true)
      }
    }
  }

  private func addColumnActions(_ menu: NSMenu, row: Int, column: Int) {
    let name = cols[column]
    let loaded = ColumnFilter.loaded(column, rows: rows)
    let filters = menu.group("grid.filter")
    let sorts = menu.group("grid.sort")
    guard loaded else {
      for m in [filters, sorts] { m.entry("grid.unloaded", "", false) {} }
      return
    }
    let sample = FieldValue(display[row][column])
    let summary = String(name.prefix(48)) + " · " + ColumnFilter.sample(sample)
    filters.addItem(NSMenuItem(title: summary, action: nil, keyEquivalent: ""))
    filters.divide()
    for test in RowCondition.allCases where test.available(sample) {
      if test == .prefix || test == .isNull { filters.divide() }
      filters.entry(test.rawValue) { [weak self] in
        self?.columnFilter = ColumnFilter(
          column: column, name: name, condition: test, value: sample)
        self?.applyFilter()
      }
    }
    let all = sourcePages > 1 && (typedPage || logicalPages) ? menu.group("cache.sortAll") : nil
    for (title, direction) in [("grid.ascending", true), ("grid.descending", false)] {
      let arrow = direction ? "arrow.up" : "arrow.down"
      sorts.entry(title, arrow) { [weak self] in
        self?.sortPage(column: column, ascending: direction)
      }
      if sortIndex == column && ascending == direction { sorts.items.last?.state = .on }
      let order = CacheOrder(column: column, ascending: direction)
      all?.entry(title, arrow) { [weak self] in
        guard let self, self.gridEditing.canLeave() else { return }
        if self.cacheOrder == order {
          guard self.sortIndex != nil else { return }
          self.sortIndex = nil
          self.renderGrid()
          return
        }
        self.sortIndex = nil
        self.cacheOrder = order
        self.applyFilter()
      }
      if cacheOrder == order { all?.items.last?.state = .on }
    }
  }

  private func requireCurrentGrid(_ m: NSMenu) {
    let request = requestNumber
    let snapshot = generation
    let version = gridVersion
    let source = resultPage
    let selected = grid.selectedRowIndexes
    let columns = grid.cellColumns
    m.requireTarget { [weak self] in
      guard let self, self.canUseGrid, self.gridVersion == version, self.resultPage == source,
        self.requestNumber == request, self.generation == snapshot,
        self.grid.selectedRowIndexes == selected, self.grid.cellColumns == columns,
        self.window?.attachedSheet == nil, let ws = self.workspace
      else { return false }
      return ws.current === self && ws.owner?.active === ws
    }
  }
}
