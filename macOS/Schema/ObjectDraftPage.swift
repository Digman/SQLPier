import AppKit

/// Programmable objects can contain arbitrary SQL. Only an editable script is
/// produced here. Execution belongs to the explicit editor command.
struct NewObjectDraft: Equatable {
  let kind: StoredObject.Kind
  let database: String, lite: Bool
  var name: String, body: String, signature: String
  var table = "", timing = "AFTER", event = "INSERT"

  func statement() throws -> String {
    guard StoredObject.valid(name), !database.isEmpty, !lite || kind.sqlite,
      !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PierError(L("object.invalidName"))
    }
    let head = "CREATE " + kind.rawValue + " " + SQL.qualified(database, name)
    let section = body.trimmingCharacters(in: .whitespacesAndNewlines)
    let code = section.hasSuffix(";") ? section : section + ";"
    let sql: String
    switch kind {
    case .view: sql = head + " AS\n" + code
    case .procedure, .function:
      sql = head + signature.trimmingCharacters(in: .whitespacesAndNewlines) + "\n" + code
    case .event: sql = head + " ON SCHEDULE " + signature + "\nDO " + code
    case .trigger:
      guard StoredObject.valid(table), ["BEFORE", "AFTER"].contains(timing),
        ["INSERT", "UPDATE", "DELETE"].contains(event)
      else { throw PierError(L("object.pickTable")) }
      let trigger = head + " " + timing + " " + event + " ON "
      sql = lite
        ? trigger + SQL.ident(table) + "\nBEGIN\n    " + code + "\nEND;"
        : trigger + SQL.qualified(database, table) + "\nFOR EACH ROW\n" + code
    }
    // A cursor inside BEGIN…END must run the CREATE as one statement.
    return try StoredObject(kind: kind, database: database, name: name, lite: lite).editorSource(sql)
  }
}

final class ObjectDraftPage: NSObject, NSTextFieldDelegate, NSTextViewDelegate {
  private let origin: TableTarget, kind: StoredObject.Kind, lite: Bool
  private let root = Panel(Design.canvas)
  private weak var panel: ToolPanel?
  private let title: NSTextField, name: NSTextField
  private let table: SchemaNamePicker, timing = popup(["AFTER", "BEFORE"])
  private let event = popup(["INSERT", "UPDATE", "DELETE"])
  private let signature = field(), spec = label("", 12, .medium)
  private let body = Editor(), preview = Editor()
  private lazy var input = scrollPane(body, horizontal: false)
  private lazy var output = scrollPane(preview, horizontal: false)
  private let source = label(L("design.body"), 12, .semibold)
  private let generated = label(L("index.preview"), 12, .semibold)
  private let status = label("", InterfaceType.caption)
  private lazy var apply = NSButton(title: L("object.asDraft"), target: self, action: #selector(open))
  private lazy var close = NSButton(title: L("ui.close"), target: self, action: #selector(dismiss))
  private lazy var copy = Button(L("ctx.copySQL"), "doc.on.doc") { [weak self] in
    if let text = try? self?.form.statement() { clipboard(text) }
  }

  init(_ ws: Workspace, kind: StoredObject.Kind, table: String?) {
    origin = TableTarget(ws)
    self.kind = kind
    lite = ws.profile.lite
    title = label(L("object.newTitle", ["kind": L(kind.key)]), InterfaceType.panelTitle, .semibold)
    name = field("", L("object.target", ["kind": L(kind.key)]))
    self.table = SchemaNamePicker(L("ui.table"), names: (ws.nodes.first?.children ?? [])
      .filter { $0.kind == "table" }.map(\.title), source: origin)
    super.init()
    self.table.reset(table ?? "")
    self.table.changed = { [weak self] in self?.refresh() }
    self.table.select = { [weak self] _ in self?.refresh() }
    root.setFrameSize(NSSize(width: 812, height: 538))
    root.add(title, name, spec, source, input, generated, output, status, apply, copy, close)
    name.delegate = self
    switch kind {
    case .view:
      spec.isHidden = true
      body.string = "SELECT 1 AS value"
    case .trigger:
      spec.stringValue = L("ui.table")
      root.add(self.table.control, timing, event)
      for choice in [timing, event] {
        choice.target = self
        choice.action = #selector(refresh)
      }
      body.string = lite ? "SELECT 1;" : "SET @last_insert_time = NOW();"
    case .function, .procedure, .event:
      spec.stringValue = L(kind == .event ? "design.schedule" : "design.signature")
      root.add(signature)
      if kind == .event {
        signature.stringValue = "EVERY 1 DAY DISABLE"
        body.string = "SELECT 1;"
      } else {
        signature.stringValue = kind == .function ? "(x INT) RETURNS INT DETERMINISTIC" : "()"
        body.string = kind == .function ? "RETURN x;" : "SELECT 1;"
      }
      signature.setAccessibilityLabel(spec.stringValue)
      signature.delegate = self
    }
    for editor in [body, preview] {
      editor.configureLiteralInput()
      editor.isEditable = editor === body
      editor.isSelectable = true
      editor.font = TextRole.sql.font
      editor.autoresizingMask = [.width]
      editor.textContainer?.widthTracksTextView = true
      editor.textContainerInset = NSSize(width: Design.size("editor", "gutter", 54), height: 10)
      editor.backgroundColor = editor === body ? Design.canvas : Design.surface
      editor.textColor = Design.text
      editor.highlight()
    }
    input.borderType = .bezelBorder
    preview.setAccessibilityLabel(generated.stringValue)
    body.setAccessibilityLabel(source.stringValue)
    body.allowsUndo = true
    body.delegate = self
    apply.bezelColor = Design.primary
    root.onResize = { [weak self] in self?.layout() }
    layout()
    refresh()
  }

  func present() {
    guard let ws = origin.workspace, origin.matches,
      let page = ws.openPage(.object, title: title.stringValue, content: root, retaining: self)
    else { return }
    panel = page
    page.preferredSave = apply
    let initial = form
    page.closeForm = { [weak self] in
      guard let draft = self?.form, draft != initial else { return .clean }
      return .object(draft)
    }
    page.draftSQL = { [weak self] in (try? self?.form.statement()) ?? "" }
    page.unfinishedDraft = { [weak self] in
      guard let self else { return false }
      let draft = self.form
      return draft != initial && (try? draft.statement()) == nil
    }
    page.focus(name)
  }

  private func layout() {
    let w = root.bounds.width, h = root.bounds.height
    title.box(18, h - 39, 240, 24)
    name.box(258, h - 42, w - 276, 28)
    spec.box(18, h - 79, 140, 21)
    if kind == .trigger {
      table.control.box(151, h - 82, w - 463, 26)
      timing.box(w - 304, h - 83, 137, 28)
      event.box(w - 159, h - 83, 141, 28)
    } else { signature.box(151, h - 82, w - 169, 26) }
    let top = h - (kind == .view ? 62 : 103)
    let half = floor((top - 61) / 2)
    source.box(18, top - 18, w - 36, 20)
    input.box(18, top - half + 1, w - 36, max(48, half - 26))
    body.frame.size.width = input.contentSize.width
    generated.box(18, top - half - 27, w - 36, 20)
    output.box(18, 58, w - 36, max(48, top - half - 92))
    preview.frame.size.width = output.contentSize.width
    let edge = DialogActions(width: w, centerY: 27).trailing([(copy, 127), (close, 90), (apply, 154)])
    status.box(18, 16, max(0, edge - 38), 22)
  }

  private var form: NewObjectDraft {
    NewObjectDraft(kind: kind, database: origin.database, lite: lite, name: name.stringValue,
      body: body.string, signature: signature.stringValue, table: table.control.stringValue,
      timing: timing.titleOfSelectedItem ?? "", event: event.titleOfSelectedItem ?? "")
  }

  func controlTextDidChange(_ obj: Notification) { refresh() }
  func textDidChange(_ notification: Notification) { refresh() }

  @objc private func refresh() {
    do {
      preview.string = try form.statement()
      apply.isEnabled = true
      status.stringValue = L("object.noEffect")
      status.textColor = Design.muted
    } catch {
      preview.string = ""
      apply.isEnabled = false
      status.stringValue = name.stringValue.isEmpty ? (name.placeholderString ?? "") : error.localizedDescription
      status.textColor = name.stringValue.isEmpty ? Design.muted : .systemRed
    }
    copy.isEnabled = apply.isEnabled
    status.toolTip = status.stringValue
  }

  @objc private func open() {
    guard let ws = origin.workspace, origin.matches, let page = panel,
      page.canSubmit(in: ws), let sql = try? form.statement()
    else { status.stringValue = L("structure.changed"); return }
    page.finishTool(.OK)
    if origin.matches { ws.draft(sql) }
  }

  @objc private func dismiss() { panel?.finishTool() }
}
