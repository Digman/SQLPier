import AppKit
import UniformTypeIdentifiers

extension Workspace {
  func shift(_ delta: Int) {
    guard !workPages.isEmpty else { return }
    display(workPages[(pageIndex + delta + pageCount) % pageCount])
  }
  func renameTab() {
    if activeTool != nil { renameWorkPage(); return }
    guard let t = current, let button = t.tabButton else { return }
    button.scrollToVisible(button.bounds)
    InlineName.begin(in: button, value: t.caption, title: L("menu.rename"), font: button.font) {
      [weak self, weak t] value in
      guard let self, let t, self.current === t else { return }
      t.caption = value
      self.select(self.index)
    }
  }
  func readStatement(_ sql: String, label: String) {
    newTab(sql: sql, title: label)
    current?.runSQL(sql)
  }
  func draft(_ sql: String) {
    let text = "-- " + L("menu.confirmTarget") + "\n" + sql
    newTab(sql: text, title: L("menu.draft"), draft: true)
    if let editor = current?.editor, sql.uppercased().contains("CREATE TRIGGER") {
      editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
    }
  }
  func tableAction(_ key: String) {
    guard let shape, !shape.view else {
      notice(L("ui.select_a_table_first"))
      return
    }
    let target = shape.target
    let lite = profile.lite
    switch key {
    case "menu.renameTable":
      renameTable(shape)
    case "menu.emptyTable", "menu.dropTable":
      guard owner?.permits(key) == true else { return }
      do { TableTarget(self).submit(try .removeTable(shape, empty: key == "menu.emptyTable")) }
      catch { notice(error.localizedDescription) }
    case "menu.duplicate":
      duplicateTable(shape)
    default:
      if lite {
        readStatement("SELECT count(*) AS row_count FROM \(target)", label: L("menu.check"))
      } else {
        draft("CHECK TABLE \(target);")
      }
    }
  }
  func template(_ word: String) {
    guard let shape, word == "SELECT" || (!shape.view && !profile.flag("readonly")) else {
      notice(L("ui.select_a_table_first"))
      return
    }
    let name = shape.table
    let target = shape.target
    metadata(columnSQL(name)) { [weak self] rows in
      guard let self, self.owner?.active === self,
        self.shape?.target.utf8.elementsEqual(target.utf8) == true, !rows.isEmpty
      else { return }
      let names: [String]
      if word == "INSERT" || word == "UPDATE" {
        guard let schema = try? DelimitedImport.schema(rows, lite: shape.lite),
          !schema.columns.isEmpty
        else {
          notice(L("row.noWrite"))
          return
        }
        names = schema.columns.map { SQL.ident($0.name) }
      } else {
        names = rows.map { SQL.ident(cellText($0[0])) }
      }
      let columns = names.joined(separator: ", ")
      let sql: String
      switch word {
      case "INSERT":
        sql =
          "INSERT INTO \(target) (\(columns))\nVALUES ("
          + names.map { _ in "?" }.joined(separator: ", ") + ");"
      case "UPDATE":
        sql =
          "UPDATE \(target)\nSET " + names.map { $0 + " = ?" }.joined(separator: ",\n    ")
          + "\nWHERE 1 = 0;"
      case "DELETE": sql = "DELETE FROM \(target)\nWHERE 1 = 0;"
      default: sql = "SELECT \(columns)\nFROM \(target)\nLIMIT 100;"
      }
      self.newTab(sql: sql, title: word + " · " + name, draft: true)
    }
  }
  func objectDraft(_ verb: String, _ kind: String, triggerTable: String? = nil) {
    guard let type = StoredObject.Kind(rawValue: kind), let tab = current,
      ["CREATE", "DROP"].contains(verb), owner?.active === self else { return }
    let command = kind + (verb == "DROP" ? ".menu.drop" : ".menu.create")
    guard owner?.permits(command) == true else { return }
    if verb == "CREATE" {
      let table = triggerTable ?? (selected?.kind == "table" ? selected?.title : nil)
      ObjectDraftPage(self, kind: type, table: table).present()
      return
    }
    let db = database, revision = refreshID
    guard let choice = selectedObject(type)?.title ?? chooseObject(type, dropping: true),
      current === tab, SQL.sameName(database, db), refreshID == revision,
      owner?.active === self, owner?.permits(command) == true else { return }
    guard StoredObject.valid(choice) else { notice(L("object.invalidName")); return }
    draft("DROP \(kind) \(SQL.qualified(db, choice));")
  }
}

extension MainWindow {
  func disconnectAll() {
    let request = CloseRequest(self, workspaces)
    guard request.confirm() else { return }
    request.releaseTools()
    for ws in workspaces {
      ws.stopBrowser()
      ws.tabs.forEach { $0.close() }
      ws.connectionOwner = nil
      ws.removeFromSuperview()
    }
    workspaces = []
    active = nil
    peer = nil
    tabs()
    updateToolbar()
  }
  struct SavedTab: Codable {
    let caption: String, sql: String, database: String
    let table: String?, view: Bool?, pinned: Bool?, cursor: Int?, selection: Int?, draft: Bool?, paused: Bool?

    /// A tool can explicitly supply an editable SQL draft. Credentials,
    /// comparison rows, execution results and write callbacks are never archived.
    init(_ page: WorkPage) {
      let tab = page.tab
      caption = page.title
      database = page.panel?.sourceDatabase ?? tab.dbName
      pinned = page.pinned
      draft = page.panel != nil || tab.changed
      paused = page.paused != nil
      if let panel = page.panel {
        sql = panel.draftSQL?() ?? ""
        table = nil
        view = nil
        cursor = nil
        selection = nil
      } else {
        sql = tab.isTablePage ? "" : tab.editor.string
        table = tab.isTablePage ? tab.tableName : nil
        view = tab.isTablePage ? tab.isView : nil
        cursor = tab.editor.selectedRange().location
        selection = tab.editor.selectedRange().length
      }
    }

    var valid: Bool {
      guard let table else { return true }
      return !table.isEmpty && !table.utf8.contains(0) && table.utf8.count <= 4096 && sql.isEmpty
    }

    var range: NSRange {
      let length = (sql as NSString).length
      let offset = min(length, max(0, cursor ?? 0))
      return NSRange(location: offset, length: min(length - offset, max(0, selection ?? 0)))
    }
  }
  struct SavedWorkspace: Codable {
    let profile: String, tabs: [SavedTab]
    let selected: Int?, active: Bool?, peer: Bool?
    let binding: WorkspaceBinding?

    static let maxBytes = 16 << 20

    static func validate(_ items: [SavedWorkspace]) throws {
      guard items.count <= 32, items.reduce(0, { $0 + $1.tabs.count }) <= 64 else {
        throw PierError(L("menu.sessionCount"))
      }
      guard !items.isEmpty, items.allSatisfy({
        !$0.profile.isEmpty && !$0.tabs.isEmpty && $0.tabs.allSatisfy(\.valid)
      }) else { throw PierError(L("menu.invalidSession")) }
    }

    static func read(_ url: URL) throws -> [SavedWorkspace] {
      let data = try TransferFile(url).smallData(maxBytes: maxBytes, sizeError: "menu.sessionSize")
      let items = try JSONDecoder().decode([SavedWorkspace].self, from: data)
      try validate(items)
      return items
    }

    init(_ ws: Workspace) {
      profile = ws.profile.str("id")
      binding = WorkspaceBinding(ws.profile)
      let detached = ws.owner?.toolsOpen.compactMap { panel -> WorkPage? in
        guard panel.surface == nil, panel.draftSQL != nil, let tab = panel.source,
          tab.workspace === ws else { return nil }
        return WorkPage(tab, panel: panel)
      } ?? []
      let snapshots = (ws.workPages + detached).compactMap { page -> (WorkPage, SavedTab)? in
        if let panel = page.panel, panel.draftSQL == nil || panel.submitting || panel.showingReceipt {
          return nil
        }
        let item = SavedTab(page)
        guard page.panel == nil || !item.sql.isEmpty else { return nil }
        return (page, item)
      }
      let pages = snapshots.map { $0.0 }
      tabs = snapshots.map { $0.1 }
      selected = pages.firstIndex { $0 === ws.selectedPage }
        ?? pages.firstIndex { $0.tab === ws.current && $0.panel == nil }
      active = ws.owner?.active === ws
      peer = ws.owner?.peer === ws
    }
  }
  func saveWorkspace() {
    let included = workspaces.filter { !$0.profile.isQuick }
    guard !included.isEmpty else { notice(L("quick.omitted")); return }
    let incomplete = toolsOpen.filter(\.skipsDraftChanges)
    var warning = incomplete.isEmpty ? "" : "\n" + L(
      "work.omittedForm", ["count": String(incomplete.count)])
    if included.count != workspaces.count { warning += "\n" + L("quick.omitted") }
    guard alert(L("menu.saveSession"), L("menu.sessionNote") + warning,
      confirm: L(incomplete.isEmpty ? "ui.save" : "work.saveWithoutForms")) else {
      incomplete.first?.displayTool()
      return
    }
    let items = included.map(SavedWorkspace.init)
    do { try SavedWorkspace.validate(items) }
    catch { notice(error.localizedDescription); return }
    let picker = NSSavePanel()
    picker.nameFieldStringValue = "Workspace.sqlpier.json"
    guard picker.runModal() == .OK, let url = picker.url else { return }
    do {
      let data = try JSONEncoder().encode(items)
      guard data.count <= SavedWorkspace.maxBytes else { throw PierError(L("menu.sessionSize")) }
      try data.write(to: url, options: .atomic)
    } catch { notice(L("ui.save_failed"), error.localizedDescription) }
  }
  /// Restored tabs are untrusted drafts. They never restore leases or execute saved SQL.
  func restoreWorkspace() {
    guard !restoringWorkspace else { return }
    let picker = NSOpenPanel()
    picker.allowedContentTypes = [.json]
    guard picker.runModal() == .OK, let url = picker.url else { return }
    do {
      reviewWorkspace(try SavedWorkspace.read(url))
    } catch { notice(L("ui.open_failed"), error.localizedDescription) }
  }

  func openReviewedWorkspace(_ items: [SavedWorkspace], profiles: [Object], bindings: [WorkspaceConnection?]) {
    var focused: Workspace?, secondary: Workspace?, last: Workspace?
    for (entry, (p, binding)) in zip(items, zip(profiles, bindings)) {
      let ws = Workspace(binding?.profile ?? p, owner: self, restore: true)
      ws.connectionOwner = binding
      workspaces.append(ws)
      let pages = entry.tabs.map { ws.restorePage($0, trusted: false) }
      let index = entry.selected.flatMap { pages.indices.contains($0) ? $0 : nil } ?? 0
      ws.database = pages[index].tab.dbName
      ws.selectDatabaseItem(ws.database)
      ws.display(pages[index])
      ws.startBrowser()
      if entry.active == true { focused = ws }
      if entry.peer == true { secondary = ws }
      last = ws
    }
    if let selected = focused ?? last {
      activate(selected)
      if let secondary, secondary !== selected { showPair(selected, secondary) }
    }
  }
}
