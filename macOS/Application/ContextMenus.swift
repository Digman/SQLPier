import AppKit

extension NSMenu {
  func entry(
    _ key: String, _ symbol: String = "", _ enabled: Bool = true, _ action: @escaping () -> Void
  ) {
    let item = CommandItem(L(key), action)
    item.identifier = NSUserInterfaceItemIdentifier(key)
    item.available = { enabled }
    item.isEnabled = enabled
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

  func group(_ key: String) -> NSMenu {
    let item = NSMenuItem(title: L(key), action: nil, keyEquivalent: "")
    item.identifier = NSUserInterfaceItemIdentifier(key)
    let group = NSMenu(title: item.title)
    addItem(item)
    item.submenu = group
    return group
  }
  func divide() { if items.last?.isSeparatorItem == false { addItem(.separator()) } }
}

extension MainWindow {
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
    m.entry("menu.same", "plus.rectangle.on.rectangle") { [weak self] in self?.open(p) }
    m.entry("ui.open_connection_in_new_window", "macwindow.badge.plus") {
      (NSApp.delegate as? App)?.makeWindow()?.open(p)
    }
    m.divide()
    if p.str("id") != "demo" {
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
    m.entry("ctx.copyName") { clipboard(p.str("name")) }
    for (delta, key) in [(-1, "ctx.before"), (1, "ctx.after")] {
      let i = workspaces.firstIndex(where: { $0 === ws }) ?? -10
      m.entry(key, delta < 0 ? "arrow.left" : "arrow.right", workspaces.indices.contains(i + delta))
      { [weak self, weak ws] in
        guard let self, let ws, let i = self.workspaces.firstIndex(where: { $0 === ws }),
          self.workspaces.indices.contains(i + delta)
        else { return }
        self.workspaces.swapAt(i, i + delta)
        self.tabs()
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
    m.entry("menu.closeAll") { [weak self] in self?.disconnectAll() }
    m.requireTarget { [weak self, weak ws] in
      guard let self, let ws else { return false }
      return self.window?.attachedSheet == nil && self.workspaces.contains { $0 === ws }
    }
    return m
  }
}

extension Workspace {
  func tabMenu(_ tab: QueryPane) -> NSMenu {
    let m = NSMenu()
    func focus(_ work: @escaping (Workspace, QueryPane) -> Void) -> () -> Void {
      { [weak self, weak tab] in
        guard let self, let tab, let i = self.tabs.firstIndex(where: { $0 === tab }) else { return }
        self.owner?.selectFocus(self)
        self.select(i)
        work(self, tab)
      }
    }
    m.entry("ui.new_query", "plus", true, focus { ws, _ in ws.newTab() })
    m.entry(
      "ctx.duplicate", "plus.square.on.square", true,
      focus { ws, q in
        ws.newTab(sql: q.editor.string, title: q.caption + " 2", draft: true)
      })
    m.entry("menu.rename", "pencil", true, focus { ws, _ in ws.renameTab() })
    m.entry("ui.save_sql", "square.and.arrow.down", true, focus { ws, q in ws.owner?.saveSQL(q) })
    m.entry("ctx.copySQL", "doc.on.doc", true, focus { _, q in clipboard(q.editor.string) })
    m.divide()
    let position = tabs.firstIndex(where: { $0 === tab }) ?? -1
    for (delta, key) in [(-1, "ctx.before"), (1, "ctx.after")] {
      m.entry(
        key, "", tabs.indices.contains(position + delta),
        focus { ws, _ in
          let to = ws.index + delta
          if ws.tabs.indices.contains(to) {
            ws.tabs.swapAt(ws.index, to)
            ws.select(to)
          }
        })
    }
    m.divide()
    m.entry("ui.close_tab", "xmark", !tab.running, focus { ws, _ in ws.closeCurrent() })
    m.entry(
      "ctx.other", "", tabs.count > 1 && !tabs.contains(where: { $0 !== tab && $0.running }),
      focus { ws, q in ws.closeOthers(q, toRight: false) })
    m.entry(
      "ctx.closeRight", "",
      position >= 0 && position < tabs.count - 1
        && !tabs.dropFirst(position + 1).contains(where: { $0.running }),
      focus { ws, q in ws.closeOthers(q, toRight: true) })
    m.requireTarget { [weak self, weak tab] in
      guard let self, let tab else { return false }
      return self.tabs.indices.contains(position) && self.tabs[position] === tab
        && self.window?.attachedSheet == nil
    }
    return m
  }
  func closeOthers(_ tab: QueryPane, toRight: Bool) {
    guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
    let removed = toRight ? Array(tabs.dropFirst(i + 1)) : tabs.filter { $0 !== tab }
    guard !removed.isEmpty, let owner, owner.canClose([self], only: removed)
    else { return }
    removed.forEach {
      $0.close()
      $0.removeFromSuperview()
    }
    tabs.removeAll { a in removed.contains { $0 === a } }
    select(tabs.firstIndex(where: { $0 === tab }) ?? 0)
  }
  func objectMenu(_ node: Node?, picker: Bool = false) -> NSMenu {
    let m = NSMenu()
    let write = !profile.flag("readonly") && current?.running != true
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
      _ key: String, _ symbol: String = "", _ enabled: Bool = true,
      _ work: @escaping (Workspace) -> Void
    ) {
      m.entry(key, symbol, enabled) { [weak self] in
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
      switch node.kind {
      case "server":
        action("ui.new_query", "plus") { $0.newTab() }
        action("profiles.edit", "pencil", profile.str("id") != "demo") { ws in
          ws.owner?.chooseConnection(ws.profile.str("id"))
        }
        if !profile.lite {
          action("menu.makeDB", "cylinder.split.1x2", write) { $0.databaseAction(.create) }
        }
      case "database":
        if picker {
          action("ui.new_query", "plus") { $0.newTab() }
          action("profiles.edit", "pencil", profile.str("id") != "demo") { ws in
            ws.owner?.chooseConnection(ws.profile.str("id"))
          }
          if !profile.lite {
            action("menu.makeDB", "cylinder.split.1x2", write) { $0.databaseAction(.create) }
          }
          m.divide()
        } else {
          action("ctx.use", "cylinder.split.1x2") { $0.useDatabase(node.title) }
        }
        action(
          "menu.relationships", "point.3.connected.trianglepath.dotted", node.title == database
        ) { $0.relationships() }
        action("schema.export", "doc.text", SQL.sameName(node.title, database) && canExportSchema) {
          guard SQL.sameName(node.title, $0.database) else { return }
          $0.exportSchema()
        }
        action("ui.create_table", "plus", write && node.title == database) { $0.tableTools(6) }
        action("ctx.copyName", "doc.on.doc") { _ in clipboard(node.title) }
        if !profile.lite {
          if !picker {
            action("menu.makeDB", "cylinder.split.1x2", write) { $0.databaseAction(.create) }
          }
          let currentDB = SQL.sameName(node.title, database)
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
        action("ctx.copyName", "doc.on.doc") { _ in clipboard(node.title) }
        action("ctx.copyFull", "doc.on.doc") { ws in
          clipboard(SQL.qualified(ws.database, node.title))
        }
      case "table", "view":
        let table = node.kind == "table"
        let target = SQL.qualified(database, node.title)
        action("ui.browse", "tablecells", canBrowseSelection) { $0.browseSelection() }
        let counting = counts.counting(node)
        action(counting ? "counts.cancel" : "ctx.count", counting ? "stop.circle" : "number") {
          ws in
          guard ws.tableNode === node, counting == ws.counts.counting(node) else { return }
          if counting { ws.counts.cancel() } else { ws.counts.exact() }
        }
        action("menu.tablePreview", "plus.rectangle") {
          $0.openSelected(separate: true)
        }
        action("structure.open", "list.bullet.rectangle") { $0.showStructure() }
        if table && !profile.lite {
          action(write ? "menu.alterTable" : "options.title", "slider.horizontal.3") {
            $0.showStructure(5)
          }
        }
        if table {
          action("menu.relationships", "point.3.connected.trianglepath.dotted") {
            $0.relationships()
          }
        }
        if table {
          action("structure.show", "doc.text") { $0.showStructure(4) }
          action("structure.copy", "doc.on.doc") { $0.copyDefinition() }
          action("object.addTrigger", "bolt", write) { $0.objectDraft("CREATE", "TRIGGER") }
        } else {
          action("object.show", "doc.text") { $0.presentObject(.view, mode: .source) }
          action("object.copy", "doc.on.doc") { $0.copyDefinition() }
          action("object.alter", "pencil", write) { $0.presentObject(.view, mode: .alter) }
          action("object.rename", "character.cursor.ibeam", write) {
            $0.presentObject(.view, mode: .rename)
          }
        }
        action("ctx.copyName") { _ in clipboard(node.title) }
        action("ctx.copyFull") { _ in clipboard(target) }
        action("ctx.insert") { ws in
          ws.current?.editor.insertText(
            target,
            replacementRange: ws.current?.editor.selectedRange() ?? .init(location: 0, length: 0))
        }
        m.divide()
        let generate = m.group("menu.sql")
        for word in ["SELECT", "INSERT", "UPDATE", "DELETE"] {
          generate.entry(word, "", word == "SELECT" || (table && write)) { [weak self] in
            if self?.selected === node { self?.template(word) }
          }
        }
        action("menu.builder", "square.and.pencil") { $0.composeQuery() }
        action("menu.dataSearch", "magnifyingglass") { $0.composeQuery(search: true) }
        action("menu.schemaDiff", "rectangle.split.2x1") { $0.owner?.compareStructures() }
        action("ui.filter_rows", "line.3.horizontal.decrease.circle") {
          $0.composeQuery(filter: true)
        }
        if table {
          let data = m.group("menu.columns")
          for (i, key) in ["structure.cols", "ui.indexes", "ui.relations", "ui.triggers"]
            .enumerated()
          {
            data.entry(key) { [weak self] in if self?.selected === node { self?.showStructure(i) } }
          }
          action("ui.add_column", "", write) { $0.tableTools(7) }
          action("ui.create_index", "", write) { $0.tableTools(8) }
          m.divide()
          for key in [
            "menu.duplicate", "menu.renameTable", "menu.check", "menu.emptyTable", "menu.dropTable",
          ] {
            action(key, "", write || (key == "menu.check" && profile.lite)) { $0.tableAction(key) }
          }
        } else {
          action("menu.drop", "", write) { $0.draft("DROP VIEW " + target + ";") }
        }
      case "fields", "column", "indexes":
        let index = node.kind == "indexes"
        if shape?.view == false {
          action("ui.create_index", "plus", write) {
            $0.showStructure(1, adding: true, preselect: node.kind == "column" ? node.title : nil)
          }
        }
        action(index ? "ui.indexes" : "structure.open", "list.bullet") {
          $0.showStructure(index ? 1 : 0)
        }
        action("structure.copy", "doc.on.doc") { $0.copyDefinition() }
        if node.kind == "column" {
          action("ctx.copyName") { _ in clipboard(node.title) }
          action("ctx.insert") { ws in
            if let e = ws.current?.editor {
              e.insertText(name, replacementRange: e.selectedRange())
            }
          }
          if let shape, !shape.view {
            action("structure.rename", "pencil", write) { ws in
              ws.presentStructure(shape, preselect: node.title, renameColumn: true)
            }
            action("structure.remove", "", write) { ws in
              guard SQL.sameName(ws.shape?.target, shape.target) else { return }
              do { TableTarget(ws).submit(try .remove(shape, .column, name: node.title)) }
              catch { notice(error.localizedDescription) }
            }
          }
        }
      case "group":
        if node.title != L("ui.views") {
          action("ui.create_table", "plus", write) { $0.tableTools(6) }
        }
        if node.title != L("ui.tables") {
          action("menu.create", "plus", write) { $0.objectDraft("CREATE", "VIEW") }
        }
      case "asset":
        action("ctx.copyName", "doc.on.doc") { _ in clipboard(node.title) }
        if let parent = tree.parent(forItem: node) as? Node {
          if parent.kind == "indexes" {
            action("ui.indexes") { $0.showStructure(1) }
          } else if let kind = objectKind(parent), let type = StoredObject.Kind(rawValue: kind) {
            action("ctx.copyFull", "doc.on.doc") { ws in
              clipboard(SQL.qualified(ws.database, node.title))
            }
            m.divide()
            action("object.show", "doc.text") { $0.presentObject(type, mode: .source) }
            action("ctx.details", "info.circle") { ws in ws.readAsset(node.title, kind) }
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
        if let kind = objectKind(node) {
          action("menu.create", "plus", write) { $0.objectDraft("CREATE", kind) }
        }
      default: break
      }
    } else {
      action("ui.create_table", "plus", write) { $0.tableTools(6) }
    }
    m.divide()
    action("menu.refresh", "arrow.clockwise") { $0.refresh() }
    action("menu.collapse", "arrow.up.left.and.arrow.down.right") {
      $0.tree.collapseItem(nil, collapseChildren: true)
    }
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
    m.divide()
    m.entry("ui.run_selection_or_current", "play.fill", canRunEditor) { [weak self] in self?.run() }
    m.entry("ui.run_all_2", "forward.end.fill", canRunEditor) { [weak self] in self?.run(all: true)
    }
    m.entry("ui.explain_2", "chart.bar", canRunEditor) { [weak self] in self?.run(explain: true) }
    if !profile.lite {
      m.entry("menu.explainExtended", "chart.bar.xaxis", canRunEditor) { [weak self] in
        self?.run(extended: true)
      }
    }
    m.entry("ui.stop", "stop.fill", canStop) { [weak self] in self?.stop() }
    m.divide()
    m.entry("ui.format", "text.alignleft") { [weak self] in self?.workspace?.owner?.formatSQL() }
    m.entry("menu.formatAll", "text.justify.left") { [weak self] in
      self?.workspace?.owner?.formatSQL(.all)
    }
    m.entry("menu.copyNormalized", "doc.on.doc", editor.selectedRange().length > 0) { [weak self] in
      self?.copyNormalized()
    }
    m.entry("ui.complete") { [weak self] in self?.editor.complete(nil) }
    m.divide()
    m.entry("menu.addFavorite", "star", !editor.string.isEmpty) { [weak self] in
      _ = self?.workspace?.owner?.addFavorite()
    }
    m.entry("menu.pickFavorite", "star.leadinghalf.filled") { [weak self] in
      self?.workspace?.owner?.favorites(preferInsert: true)
    }
    m.entry("ui.query_history", "clock", !history.isEmpty) { [weak self] in self?.pickHistory() }
    m.divide()
    for (title, command) in [
      ("menu.comment", "comment"), ("menu.uncomment", "uncomment"), ("menu.upper", "upper"),
      ("menu.lower", "lower"),
    ] {
      m.entry(title) { [weak self] in self?.editor.transformSelection(command) }
    }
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
    let more = m.addGridCopies(
      selected: grid.numberOfSelectedRows, visible: display.count,
      block: block, cell: !rowHeader
    ) { [weak self] operation in
      self?.copyGrid(operation, row: row, column: column)
    }
    more.divide()
    addCompleteResult(more)
    let single = grid.numberOfSelectedRows == 1
    let actions = [(5, "ui.copy_insert"), (6, "ui.copy_update"), (7, "ui.copy_in_list")].filter {
      (!rowHeader || $0.0 != 7) && allowsRowAction($0.0, column: column)
    }
    if !actions.isEmpty {
      let sql = more.group("ctx.copyAs")
      for (idx, key) in actions {
        sql.entry(key) { [weak self] in
          guard let self, self.allowsRowAction(idx, column: column) else { return }
          self.editRows(idx, at: column)
        }
      }
    }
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
        let group = m.group("row.setColumn")
        m.items.last?.title = L(
          "row.setColumn", ["name": cols[column], "n": String(grid.numberOfSelectedRows)])
        let choices: [(RowMutation.Mode, String)] = [
          (.null, "row.setNull"), (.text, "row.setEmpty"), (.emptyBytes, "row.setEmptyBytes"),
          (.databaseDefault, "row.resetDefault"),
        ]
        for (mode, key) in choices where quick.contains(mode) {
          group.entry(key) { [weak self] in self?.presetRow(mode, column: column) }
        }
      }
    }
    let edits = [
      "ui.edit_cell", "ui.insert_row", "ui.duplicate_row", "ui.delete_selected_rows",
      "ui.paste_tsv",
    ].enumerated().filter { i, _ in
      (!gridEditing.visible || i == 4) && (i != 0 || (single && !rowHeader))
        && allowsRowAction(i, column: column)
    }
    if !edits.isEmpty {
      let edit = m.group("ui.row_actions")
      for (i, key) in edits {
        edit.entry(key) { [weak self] in
          guard let self, self.allowsRowAction(i, column: column) else { return }
          self.editRows(i, at: column)
        }
      }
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
        self?.grid.refreshSelection()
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
    if sortIndex != nil {
      m.entry("grid.resetSort", "arrow.uturn.backward") { [weak self] in
        self?.sortIndex = nil
        self?.renderGrid()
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
    let summary = String(name.prefix(48)) + "   ·   " + ColumnFilter.sample(sample)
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
    for (title, direction) in [("grid.ascending", true), ("grid.descending", false)] {
      sorts.entry(title, direction ? "arrow.up" : "arrow.down") { [weak self] in
        self?.sortIndex = column
        self?.ascending = direction
        self?.renderGrid()
      }
      if sortIndex == column && ascending == direction { sorts.items.last?.state = .on }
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
