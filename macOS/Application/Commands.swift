import AppKit
import UniformTypeIdentifiers

extension Workspace {
  func shift(_ delta: Int) {
    guard !tabs.isEmpty else { return }
    select((index + delta + tabs.count) % tabs.count)
  }
  func renameTab() {
    guard let t = current, let value = ask(L("menu.rename"), t.caption), !value.isEmpty else {
      return
    }
    t.caption = value
    select(index)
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
  func databaseDraft(_ verb: String) {
    guard let name = ask(L("menu.name"), verb == "CREATE" ? "" : database), !name.isEmpty else {
      return
    }
    draft(
      verb + " DATABASE " + SQL.ident(name) + (verb == "DROP" ? ";" : " CHARACTER SET utf8mb4;"))
  }
  func tableDraft(_ key: String) {
    guard let shape, !shape.view else {
      notice(L("ui.select_a_table_first"))
      return
    }
    let table = shape.table
    let target = shape.target
    let lite = profile.lite
    switch key {
    case "menu.renameTable":
      guard let name = ask(L(key), table), !name.isEmpty, name != table else { return }
      draft(
        lite
          ? "ALTER TABLE \(target) RENAME TO \(SQL.ident(name));"
          : "RENAME TABLE \(target) TO \(SQL.qualified(database,name));")
    case "menu.emptyTable": draft((lite ? "DELETE FROM " : "TRUNCATE TABLE ") + target + ";")
    case "menu.dropTable": draft("DROP TABLE " + target + ";")
    case "menu.duplicate":
      guard let name = ask(L(key), table + "_copy"), !name.isEmpty, name != table else { return }
      let dest = SQL.qualified(database, name)
      draft(
        lite
          ? "CREATE TABLE \(dest) AS SELECT * FROM \(target);"
          : "CREATE TABLE \(dest) LIKE \(target);\nINSERT INTO \(dest) SELECT * FROM \(target);")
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
  func objectDraft(_ verb: String, _ kind: String) {
    guard let type = StoredObject.Kind(rawValue: kind), let tab = current,
      ["CREATE", "DROP"].contains(verb), owner?.active === self
    else { return }
    let command = kind + (verb == "DROP" ? ".menu.drop" : ".menu.create")
    guard owner?.permits(command) == true else { return }
    let db = database
    let version = refreshID
    let title = L("object.target", ["kind": L(type.key)])
    let selectedName = verb == "DROP" ? selectedObject(type)?.title : nil
    let name: String
    var triggerTable: String?
    if verb == "CREATE" && type == .trigger {
      let view = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 70))
      let trigger = field("", title)
      let table = NSComboBox(frame: .zero)
      table.addItems(withObjectValues: (nodes.first?.children ?? []).prefix(500).map(\.title))
      table.isEditable = true
      table.stringValue = selected?.kind == "table" ? selected?.title ?? "" : ""
      table.completes = true
      table.setAccessibilityLabel(L("ui.table"))
      let key = label(title, 12, .medium)
      let tableLabel = label(L("ui.table"), 12, .medium)
      trigger.box(126, 41, 312, 24)
      table.box(126, 4, 312, 26)
      key.box(0, 43, 122, 22)
      tableLabel.box(0, 6, 122, 22)
      view.add(key, trigger, tableLabel, table)
      guard alert(L("object.addTrigger"), db, confirm: L("object.asDraft"), accessory: view) else {
        return
      }
      guard StoredObject.valid(table.stringValue) else {
        notice(L("object.pickTable"))
        return
      }
      name = trigger.stringValue
      triggerTable = table.stringValue
    } else if let selectedName {
      name = selectedName
    } else {
      guard let typed = ask(title) else { return }
      name = typed
    }
    guard StoredObject.valid(name) else {
      notice(L("object.invalidName"))
      return
    }
    guard current === tab, SQL.sameName(database, db), refreshID == version, owner?.active === self,
      owner?.permits(command) == true
    else { return }
    let target = SQL.qualified(database, name)
    if verb == "DROP" {
      draft("DROP \(kind) \(target);")
      return
    }
    let body: String
    switch kind {
    case "VIEW": body = " AS\nSELECT 1 AS value"
    case "FUNCTION": body = "(x INT) RETURNS INT DETERMINISTIC\nRETURN x"
    case "PROCEDURE": body = "()\nSELECT 1"
    case "EVENT": body = " ON SCHEDULE EVERY 1 DAY DISABLE\nDO SELECT 1"
    default:
      guard let table = triggerTable else { return }
      let ref = SQL.qualified(database, table)
      body =
        profile.lite
        ? " AFTER INSERT ON \(SQL.ident(table))\nBEGIN\n    SELECT 1;\nEND"
        : " AFTER INSERT ON \(ref) FOR EACH ROW\nSET @last_insert_time = NOW()"
    }
    draft("CREATE \(kind) \(target)\(body);")
  }
}

extension MainWindow {
  func disconnectAll() {
    guard canClose(workspaces) else { return }
    for ws in workspaces {
      ws.stopBrowser()
      ws.tabs.forEach { $0.close() }
      ws.removeFromSuperview()
    }
    workspaces = []
    active = nil
    peer = nil
    tabs()
    updateToolbar()
  }
  struct SavedTab: Codable { let caption: String, sql: String, database: String }
  struct SavedWorkspace: Codable { let profile: String, tabs: [SavedTab] }
  func saveWorkspace() {
    guard alert(L("menu.saveSession"), L("menu.sessionNote"), confirm: L("ui.save")) else { return }
    let items = workspaces.map { ws in
      SavedWorkspace(
        profile: ws.profile.str("id"),
        tabs: ws.tabs.map {
          SavedTab(caption: $0.caption, sql: $0.editor.string, database: $0.dbName)
        })
    }
    let picker = NSSavePanel()
    picker.nameFieldStringValue = "Workspace.sqlpier.json"
    guard picker.runModal() == .OK, let url = picker.url else { return }
    do {
      let data = try JSONEncoder().encode(items)
      guard data.count <= 16 << 20 else { throw PierError(L("ui.request_too_large")) }
      try data.write(to: url, options: .atomic)
    } catch { notice(L("ui.save_failed"), error.localizedDescription) }
  }
  /// Restored tabs are untrusted drafts. They never restore leases or execute saved SQL.
  func restoreWorkspace() {
    let picker = NSOpenPanel()
    picker.allowedContentTypes = [.json]
    guard picker.runModal() == .OK, let url = picker.url else { return }
    do {
      guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 16 << 20 else {
        throw PierError(L("ui.request_too_large"))
      }
      let items = try JSONDecoder().decode([SavedWorkspace].self, from: Data(contentsOf: url))
      guard !items.isEmpty, items.count <= 32, items.reduce(0, { $0 + $1.tabs.count }) <= 64,
        items.allSatisfy({ entry in
          !entry.tabs.isEmpty
            && profiles.contains { $0.str("id") == entry.profile && !$0.flag("locked") }
        })
      else { throw PierError(L("menu.invalidSession")) }
      for item in items {
        if let p = profiles.first(where: { $0.str("id") == item.profile }),
          !item.tabs.allSatisfy({ DatabaseScope.accepts($0.database, for: p) })
        {
          throw PierError(L("catalog.restore"))
        }
      }
      let names = items.compactMap { item in
        profiles.first { $0.str("id") == item.profile }?.str("name")
      }
      guard alert(L("menu.openSession"), names.joined(separator: "\n"), confirm: L("ui.open"))
      else { return }
      guard embedded?.canSwitch() != false else { return }
      for entry in items {
        guard let p = profiles.first(where: { $0.str("id") == entry.profile }) else { continue }
        let ws = Workspace(p, owner: self, restore: true)
        workspaces.append(ws)
        for t in entry.tabs {
          ws.database = p.lite ? "main" : t.database.isEmpty ? p.str("database") : t.database
          ws.newTab(sql: t.sql, title: t.caption)
        }
        ws.startBrowser()
        activate(ws)
      }
    } catch { notice(L("ui.open_failed"), error.localizedDescription) }
  }
}
