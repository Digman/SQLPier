import AppKit

extension TableShape {
  /// Copy the table definition and optionally its writable columns. Independent
  /// triggers and SQLite CREATE INDEX statements are not included.
  func copyStatement(to name: String, data: Bool, fields: Cells) throws -> String {
    guard !view, StoredObject.valid(name), !SQL.sameName(name, table),
      lite ? name.caseInsensitiveCompare(table) != .orderedSame : name.unicodeScalars.count <= 64
    else { throw PierError(L("copyTable.invalid")) }
    let destination = SQL.qualified(database, name)
    var sql: String
    if lite {
      guard let first = fields.first, first.count == 7, let ddl = first[6] as? String,
        let prefix = ddl.range(
          of:
            #"(?is)\A\s*CREATE\s+TABLE\s+(?:\x60(?:\x60\x60|[^\x60])+\x60|"(?:[^"]|"")+"|'(?:[^']|'')+'|\[[^\]]+\]|[^\s('"\x60\[]+)\s*(?=\()"#,
          options: .regularExpression),
        SQLScript(ddl, lite: true).statements.count == 1
      else { throw PierError(L("copyTable.unsupported")) }
      sql = "CREATE TABLE " + destination + " " + ddl[prefix.upperBound...]
      if !sql.hasSuffix(";") { sql += ";" }
    } else {
      sql = "CREATE TABLE " + destination + " LIKE " + target + ";"
    }
    guard data else { return sql }
    var names = [String]()
    for field in fields {
      guard field.count >= 6, let name = field[0] as? String, !name.isEmpty,
        let extra = field[5] as? String
      else { throw PierError(L("structure.fail")) }
      let flags = extra.uppercased().split(separator: " ")
      if !flags.contains("GENERATED") { names.append(SQL.ident(name)) }
    }
    guard !names.isEmpty else { throw PierError(L("structure.fail")) }
    let columns = names.joined(separator: ", ")
    return sql + "\nINSERT INTO \(destination) (\(columns))\nSELECT \(columns) FROM \(target);"
  }
}

extension Workspace {
  func renameTable(_ source: TableShape, retry: String? = nil) {
    guard let node = tableNode, owner?.permits("menu.renameTable") == true else { return }
    let row = tree.row(forItem: node)
    let host: NSView
    var title: NSTextField?
    if row >= 0 && !side.isHidden {
      tree.scrollRowToVisible(row)
      guard let cell = tree.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
      else { return }
      host = cell
      title = cell.textField
    } else if let tab = current, tab.tableName.utf8.elementsEqual(source.table.utf8) {
      if tab.previewActive {
        host = tab.tableBar.target
      } else if let button = tab.tabButton {
        host = button
      } else {
        return
      }
    } else {
      return
    }
    let destination = TableTarget(self)
    InlineName.begin(
      in: host, over: title, value: source.table, title: L("menu.renameTable"), retry: retry,
      validate: { value in
        !source.lite && value.unicodeScalars.count > 64 ? L("object.invalidName") : nil
      }
    ) { [weak self, weak node] value in
      guard let self, let node, self.tableNode === node, self.owner?.active === self,
        self.owner?.permits("menu.renameTable") == true, destination.matches,
        SQL.sameName(self.shape?.target, source.target)
      else { return }
      do {
        destination.submit(try .rename(source, to: value), rejected: { [weak self] error in
          notice(error)
          guard destination.matches, SQL.sameName(self?.shape?.target, source.target) else { return }
          self?.renameTable(source, retry: value)
        })
      } catch { notice(error.localizedDescription) }
    }
  }

  func duplicateTable(_ source: TableShape) {
    guard let window, window.attachedSheet == nil, owner?.permits("menu.duplicate") == true else {
      return
    }
    let form = Form(424)
    let title = field(String(source.table.unicodeScalars.prefix(59)) + "_copy")
    let include = NSButton(checkboxWithTitle: L("copyTable.data"), target: nil, action: nil)
    include.font = InterfaceType.actionFont
    form.row(L("copyTable.target"), title)
    form.row("", include)
    include.frame.origin.x = title.frame.minX
    include.frame.size.width = title.frame.width
    let hint = NSTextField(
      wrappingLabelWithString: L(source.lite ? "copyTable.sqlite" : "copyTable.mysql"))
    hint.font = InterfaceType.actionFont
    hint.textColor = Design.muted
    hint.box(0, form.cursor + 4, form.width, 44)
    hint.isSelectable = true
    form.addSubview(hint)
    form.frame.size.height = hint.frame.maxY
    let dialog = FormDialog(
      L("copyTable.title"), profile.str("name") + "  /  " + source.target, confirm: L("ui.copy"),
      content: form, defaultAction: true, tool: true)
    dialog.requireText([title])
    let destination = TableTarget(self)
    dialog.submit = { [weak self, weak dialog] in
      guard let self, let dialog, dialog.apply.isEnabled else { return }
      let name = title.stringValue
      let data = include.state == .on
      func failed(_ text: String) {
        hint.stringValue = text
        hint.toolTip = text
        hint.textColor = .systemRed
        include.isEnabled = true
        title.isEditable = true
        dialog.apply.isEnabled = !title.stringValue.isEmpty
        dialog.panel.makeFirstResponder(title)
      }
      func received(_ result: Result<Any, Error>) {
        guard dialog.panel.presented else { return }
        do {
          guard destination.matches else { throw PierError(L("structure.changed")) }
          guard let metadata = try result.get() as? Object, !metadata.flag("truncated") else {
            throw PierError(L("structure.fail"))
          }
          let change = try TableChange.copy(source, to: name, data: data, fields: metadata.rows)
          destination.submit(change, panel: dialog.panel, completed: { [weak dialog] in
            dialog?.finish(.OK)
          }, rejected: failed)
        } catch { failed(error.localizedDescription) }
      }
      guard destination.matches else { failed(L("structure.changed")); return }
      title.isEditable = false
      include.isEnabled = false
      dialog.apply.isEnabled = false
      if !source.lite && !data {
        received(.success(Object()))
        return
      }
      hint.stringValue = L("structure.read", ["name": source.table])
      hint.textColor = Design.muted
      let sql = source.lite ? TableShape.sqliteFields(table: source.table, definitions: true)
        : self.columnSQL(source.table)
      self.readSchema(sql, received)
    }
    dialog.present(in: self, retaining: dialog)
    dialog.panel.makeFirstResponder(title)
    title.selectText(nil)
  }
}
