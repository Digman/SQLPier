import AppKit

/// A column edit is a draft. Preserve the full existing MySQL definition because
/// reconstructing it from SHOW COLUMNS can discard collation or generated attributes.
final class ColumnDesigner: NSObject, NSComboBoxDelegate, NSTextViewDelegate {
  let shape: TableShape, columns: [String], original: String?
  let root = Panel(.windowBackgroundColor), name = field(), type = NSComboBox(),
    value = field("", L("column.hint"))
  let heading = label("", InterfaceType.panelTitle, .semibold), target = label("", 12),
    message = label("", 12)
  let nameTitle = label(L("ui.column"), 12, .medium), typeTitle = label(L("ui.type"), 12, .medium)
  let defaultTitle = label(L("structure.default"), 12, .medium),
    positionTitle = label(L("column.position"), 12, .medium)
  let rawTitle = label(L("structure.definition"), 12, .medium),
    sqlTitle = label(L("index.preview"), 12, .semibold)
  let required = NSButton(checkboxWithTitle: L("column.required"), target: nil, action: nil)
  let defaults: NSPopUpButton, position: NSPopUpButton
  let comment = field(), commentTitle = label(L("structure.comment"), 12, .medium)
  let raw = NSTextView(), preview = SQLPreview()
  lazy var definition = scrollPane(raw, horizontal: false)
  lazy var statement = scrollPane(preview, horizontal: false)
  lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(back))
  lazy var apply = NSButton(title: L("ui.save"), target: self, action: #selector(accept))
  var finish: ((String?) -> Void)?
  let reader = OptionReader(), encoding = EncodingControls()
  let charsetTitle = label(L("options.charset"), 12, .medium),
    ruleTitle = label(L("options.collation"), 12, .medium)
  let unsigned = NSButton(checkboxWithTitle: L("options.unsigned"), target: nil, action: nil)
  let style = NSSegmentedControl(
    labels: [L("options.form"), L("options.advancedDefinition")], trackingMode: .selectOne,
    target: nil, action: nil)
  let initial: String
  var parsed: MySQLColumn?
  var server: MySQLCatalog?
  private var pendingCatalog: Result<MySQLCatalog, Error>?
  var submitting = false {
    didSet {
      if full { raw.isEditable = !submitting }
      if !submitting, let result = pendingCatalog {
        pendingCatalog = nil
        receiveCatalog(result)
      }
    }
  }
  weak var workspace: Workspace?
  var loadError: String?
  var full: Bool { original != nil && style.selectedSegment == 1 }
  var fieldNames: [String] { columns.filter { !SQL.sameName(original, $0) } }
  var lastType = ""
  var editedEncoding: CharacterOptions?
  lazy var retry = Button("", "arrow.clockwise", tip: L("options.retry")) { [weak self] in
    if let self, let ws = self.workspace { self.load(ws) }
  }
  init(shape: TableShape, columns: [String], existing: String? = nil, initial: String = "") {
    self.shape = shape
    self.columns = columns
    self.original = existing
    self.initial = initial
    self.parsed = existing == nil ? nil : MySQLColumn(initial)
    defaults = popup(
      [L("column.noDefault"), L("column.literal"), "NULL"]
        + (shape.lite ? [] : ["CURRENT_TIMESTAMP"]))
    position = popup(
      [L(existing == nil ? "column.last" : "row.keep"), L("column.first")]
        + (shape.lite
          ? []
          : columns.filter { !SQL.sameName(existing, $0) }.map { L("column.after", ["name": $0]) }))
    super.init()
    target.stringValue = shape.target
    target.textColor = Design.muted
    target.alignment = .right
    heading.stringValue = L(existing == nil ? "ui.add_column" : "structure.modify")
    name.stringValue = existing ?? ""
    name.isEditable = existing == nil
    name.delegate = self
    type.addItems(withObjectValues: ColumnDraft.types)
    type.stringValue = shape.lite ? "TEXT" : "VARCHAR(255)"
    type.delegate = self
    type.toolTip = L("design.typeHelp")
    value.delegate = self
    comment.delegate = self
    for control: NSControl in [type, defaults, position, required, unsigned] {
      control.target = self
      control.action = #selector(refresh)
    }
    for (control, title) in [
      (name as NSControl, nameTitle), (type, typeTitle), (defaults, defaultTitle),
      (position, positionTitle), (comment, commentTitle),
    ] { control.setAccessibilityLabel(title.stringValue) }
    for box in [raw, preview] {
      box.configureLiteralInput()
      box.font = TextRole.sql.font
      box.textContainerInset = NSSize(width: 9, height: 7)
      box.autoresizingMask = [.width]
      box.backgroundColor = Design.canvas
    }
    raw.textColor = Design.text
    raw.string = initial
    raw.delegate = self
    raw.setAccessibilityLabel(rawTitle.stringValue)
    preview.setAccessibilityLabel(sqlTitle.stringValue)
    for pane in [definition, statement] { pane.borderType = .bezelBorder }
    cancel.useLocalKey("\u{1b}")
    apply.useLocalKey("\r", .command)
    root.add(heading, target, nameTitle, name, sqlTitle, statement, message, cancel, apply)
    root.add(typeTitle, type, defaultTitle, defaults, value, required)
    if !shape.lite {
      root.add(
        commentTitle, comment, charsetTitle, encoding.charset,
        ruleTitle, encoding.collation, unsigned, retry)
      retry.isHidden = true
      encoding.changed = { [weak self] in self?.encodingChanged() }
      if existing != nil {
        root.add(rawTitle, definition, style)
        style.target = self
        style.action = #selector(switchStyle)
        style.selectedSegment = parsed?.attributes == nil ? 1 : 0
        populateForm()
      }
    }
    root.onResize = { [weak self] in self?.layout() }
    root.box(0, 0, 896, shape.lite ? 500 : 556)
    layout()
    refresh()
  }
  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    heading.box(22, h - 40, 243, 26)
    target.box(268, h - 38, w - 290, 22)
    nameTitle.box(23, h - 86, 104, 22)
    name.box(130, h - 89, w - (original == nil ? 152 : 398), 28)
    style.box(w - 258, h - 91, 238, 30)
    typeTitle.box(23, h - 126, 104, 22)
    type.box(130, h - 130, w - (shape.lite ? 388 : 514), 28)
    unsigned.box(w - 364, h - 126, 152, 23)
    required.box(w - 204, h - 126, 188, 23)
    defaultTitle.box(23, h - 167, 104, 22)
    defaults.box(127, h - 171, 212, 31)
    value.box(350, h - 170, w - 372, 28)
    let y: CGFloat = full ? h - 123 : h - 207
    charsetTitle.box(23, y, 103, 22)
    let csWidth = floor((w - 160) * 0.33)
    encoding.charset.box(127, y - 4, csWidth, 30)
    ruleTitle.box(141 + csWidth, y, 103, 22)
    encoding.collation.box(239 + csWidth, y - 4, w - 286 - csWidth, 30)
    retry.box(w - 46, y - 2, 28, 26)
    positionTitle.box(23, h - (full ? 287 : 247), 104, 22)
    position.box(127, h - (full ? 291 : 251), w - 146, 31)
    commentTitle.box(23, h - 287, 104, 22)
    comment.box(130, h - 290, w - 152, 28)
    rawTitle.box(23, h - 166, 104, 22)
    definition.box(130, h - 247, w - 152, 88)
    for v: NSView in [
      typeTitle, type, defaultTitle, defaults, value, required, unsigned,
      commentTitle, comment,
    ] { v.isHidden = full }
    definition.isHidden = !full
    rawTitle.isHidden = !full
    let top = h - (shape.lite ? 211 : 328)
    sqlTitle.box(23, top, 230, 22)
    statement.box(22, 63, w - 44, top - 70)
    preview.frame.size.width = statement.contentSize.width
    raw.frame.size.width = definition.contentSize.width
    let edge = DialogActions(width: w, centerY: 29).trailing([(cancel, 102), (apply, 186)])
    message.box(22, 17, edge - 22 - DialogActions.gap, 24)
  }
  func sql() throws -> String {
    let column = original ?? name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !column.isEmpty, !column.contains("\0") else { throw PierError(L("column.newTip")) }
    let start = "ALTER TABLE " + shape.target
    if original != nil {
      let definition = try currentDefinition()
      guard MySQLColumn.singleDefinition(definition) else { throw PierError(L("column.invalid")) }
      return start + " MODIFY COLUMN " + SQL.ident(column) + " " + definition
        + positionClause + ";"
    }
    guard !columns.contains(where: { $0.caseInsensitiveCompare(column) == .orderedSame }) else {
      throw PierError(L("column.duplicate"))
    }
    let spec = type.stringValue.trimmingCharacters(in: .whitespaces).uppercased()
    guard ColumnDraft.validType(spec) else {
      throw PierError(L("design.invalidType", ["name": column]))
    }
    var sql = start + " ADD COLUMN " + SQL.ident(column) + " " + spec
    if !shape.lite {
      if unsigned.state == .on && ColumnDraft.numericType(spec) { sql += " UNSIGNED" }
      if ColumnDraft.characterType(spec), !encoding.value.inherit {
        sql += " " + (try encoding.value.sql(using: server))
      }
      guard comment.stringValue.unicodeScalars.count <= 1024 else {
        throw PierError(L("options.badColumnComment"))
      }
    }
    if required.state == .on {
      guard defaults.indexOfSelectedItem != 2, !shape.lite || defaults.indexOfSelectedItem == 1
      else { throw PierError(L("column.invalidDefault")) }
      sql += " NOT NULL"
    }
    switch defaults.indexOfSelectedItem {
    case 1: sql += " DEFAULT " + (try ColumnDraft.literal(value.stringValue, lite: shape.lite))
    case 2: sql += " DEFAULT NULL"
    case 3:
      guard let time = FieldSpec.clock(spec) else { throw PierError(L("column.invalidDefault")) }
      sql += " DEFAULT " + time
    default: break
    }
    if !shape.lite {
      if !comment.stringValue.isEmpty {
        sql += " COMMENT " + (try ColumnDraft.literal(comment.stringValue, lite: false))
      }
      sql += positionClause
    }
    return sql + ";"
  }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    guard notification.object as? NSComboBox === type, !full,
      let value = type.objectValueOfSelectedItem as? String else { return }
    if type.stringValue != value { type.stringValue = value }
    refresh()
  }
  func controlTextDidChange(_ n: Notification) { refresh() }
  func controlTextDidEndEditing(_ n: Notification) { refresh() }
  func textDidChange(_ n: Notification) {
    if full {
      parsed = MySQLColumn(raw.string)
      resetEncoding()
    }
    refresh()
  }
  @objc func refresh() {
    guard !submitting else { return }
    if !shape.lite && !full && lastType != type.stringValue {
      resetEncoding(keepSelection: true)
    }
    value.isEnabled = defaults.indexOfSelectedItem == 1
    do {
      preview.showSQL(try sql(), lite: shape.lite)
      apply.isEnabled = true
      if original != nil, let definition = try? currentDefinition(),
        definition.utf8.elementsEqual(initial.utf8),
        position.indexOfSelectedItem == 0
      {
        apply.isEnabled = false
      }
      message.textColor = loadError == nil ? Design.muted : .systemOrange
      message.stringValue =
        loadError
        ?? L(
          original == nil
            ? "design.typeHelp"
            : full
              ? "column.editTip" : (apply.isEnabled ? "structure.preview" : "options.unchanged"))
    } catch {
      preview.showSQL("", lite: shape.lite)
      apply.isEnabled = false
      message.textColor = name.stringValue.isEmpty ? Design.muted : .systemRed
      message.stringValue = error.localizedDescription
    }
    message.toolTip = message.stringValue
  }
  @objc func back() { finish?(nil) }
  @objc func accept() {
    refresh()
    if apply.isEnabled { finish?(preview.string) }
  }
}

extension ColumnDesigner {
  var positionClause: String {
    let i = position.indexOfSelectedItem
    if i == 1 { return " FIRST" }
    if fieldNames.indices.contains(i - 2) { return " AFTER " + SQL.ident(fieldNames[i - 2]) }
    return ""
  }
  func load(_ ws: Workspace) {
    workspace = ws
    retry.isHidden = true
    loadError = nil
    reader.load(ws) { [weak self] response in
      guard let self, self.root.window != nil else { return }
      self.receiveCatalog(response.map { $0.0 })
    }
  }
  private func receiveCatalog(_ result: Result<MySQLCatalog, Error>) {
    // 安装字符集会重新启用编辑控件，不能覆盖正在等待写入回执的表单。
    if submitting { pendingCatalog = result; return }
    switch result {
    case .success(let catalog): install(catalog)
    case .failure(let error):
      loadError = L("options.missing") + " " + error.localizedDescription
      retry.isHidden = false
      refresh()
    }
  }
  func install(_ catalog: MySQLCatalog) {
    server = catalog
    loadError = nil
    retry.isHidden = true
    resetEncoding()
    refresh()
  }
  func populateForm() {
    guard let p = parsed, let fields = p.attributes else { return }
    type.stringValue = p.type
    required.state = fields.required ? .on : .off
    defaults.selectItem(at: fields.kind)
    value.stringValue = fields.value
    comment.stringValue = fields.comment
    unsigned.state = p.numberFlags.uppercased().contains("UNSIGNED") ? .on : .off
  }
  func resetEncoding(keepSelection: Bool = false) {
    let spec = full ? parsed?.type ?? "" : type.stringValue
    let allowed = ColumnDraft.characterType(spec)
    var available = allowed
    var pair = CharacterOptions()
    if !keepSelection { editedEncoding = nil }
    if allowed && keepSelection && !full, let editedEncoding {
      pair = editedEncoding
    } else if allowed, let server, let p = parsed, p.text {
      if let found = p.characterOptions(server) { pair = found } else { available = false }
    }
    encoding.set(server, value: pair, inherit: L("options.table"), enabled: available)
    if !available {
      encoding.charset.toolTip = L(allowed ? "options.unsupported" : "options.notText")
      encoding.collation.toolTip = encoding.charset.toolTip
    }
    unsigned.isEnabled =
      ColumnDraft.numericType(spec)
      && parsed?.numberFlags.uppercased().contains("ZEROFILL") != true
    lastType = spec
  }
  func encodingChanged() {
    if !full { editedEncoding = encoding.value }
    if full, let server, let p = parsed {
      do {
        raw.string = try p.encoded(encoding.value, server)
        parsed = MySQLColumn(raw.string)
      } catch {
        preview.showSQL("", lite: shape.lite)
        message.stringValue = error.localizedDescription
        apply.isEnabled = false
        return
      }
    }
    refresh()
  }
  @objc func switchStyle() {
    if full {
      style.selectedSegment = 0
      do {
        let field = try currentDefinition()
        raw.string = field
        parsed = MySQLColumn(field)
        style.selectedSegment = 1
      } catch {
        refresh()
        return
      }
    } else {
      parsed = MySQLColumn(raw.string)
      guard parsed?.attributes != nil else {
        style.selectedSegment = 1
        message.stringValue = L("options.unsupported")
        message.toolTip = message.stringValue
        message.textColor = .systemOrange
        return
      }
      populateForm()
    }
    resetEncoding()
    layout()
    refresh()
  }
  func currentDefinition() throws -> String {
    if full { return raw.string.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard let p = parsed, let attributes = p.attributes else {
      throw PierError(L("column.invalid"))
    }
    let spec = type.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !spec.utf8.contains(92) else { throw PierError(L("column.invalid")) }
    let sameType = spec.utf8.elementsEqual(p.type.utf8)
    guard sameType || ColumnDraft.validType(spec.uppercased()) else {
      throw PierError(L("design.invalidType", ["name": name.stringValue]))
    }
    var line = sameType ? p.type : spec.uppercased()
    if ColumnDraft.numericType(spec) {
      let enabled = unsigned.state == .on
      line +=
        enabled == p.numberFlags.uppercased().contains("UNSIGNED")
        ? p.numberFlags : enabled ? " UNSIGNED" : ""
    }
    if ColumnDraft.characterType(spec) {
      if let server, encoding.charset.isEnabled, p.characterOptions(server) != encoding.value {
        if !encoding.value.inherit { line += " " + (try encoding.value.sql(using: server)) }
      } else if p.text {
        line += p.encodingClause
      }
    }
    line += try attributes.render(
      required: required.state == .on, kind: defaults.indexOfSelectedItem,
      value: value.stringValue, comment: comment.stringValue, spec: spec)
    return line
  }
}
