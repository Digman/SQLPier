import AppKit

/// The inspector retains these controls while the user switches to the DDL
/// or index pages. Only an explicit refresh replaces the metadata snapshot.
final class AlterTableEditor: NSObject {
  weak var inspector: Structure?
  let options = TableOptionControls(), reader = OptionReader()
  let area = Panel(Design.canvas), caption = label(L("index.preview"), 12, .semibold)
  let text = NSTextView()
  lazy var preview = scrollPane(text, horizontal: false)
  lazy var apply = NSButton(title: L("tableChange.saveChanges"), target: self, action: #selector(accept))
  lazy var reset = NSButton(title: L("options.reset"), target: self, action: #selector(revert))
  var dirty: Bool {
    guard let old = options.original else { return false }
    return options.convert.state == .on || options.value != old
      || !options.comment.stringValue.utf8.elementsEqual(old.comment.utf8)
  }
  var active: Bool { inspector?.page == 5 }
  init(_ inspector: Structure) {
    self.inspector = inspector
    super.init()
    text.isEditable = false
    text.isRichText = false
    text.isSelectable = true
    text.textContainerInset = NSSize(width: 10, height: 8)
    text.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    text.backgroundColor = Design.surface
    text.textColor = Design.keyword
    text.autoresizingMask = [.width]
    text.setAccessibilityLabel(L("index.preview"))
    area.add(options.header, options.body, caption, preview)
    area.onResize = { [weak self] in self?.layout() }
    options.changed = { [weak self] in self?.refresh() }
    inspector.root.add(area, apply, reset)
    show(false)
  }
  func layout() {
    let w = area.bounds.width
    let h = area.bounds.height
    options.header.box(0, h - 64, w, 64)
    options.body.box(0, h - 287, w, 223)
    caption.box(22, h - 311, w - 44, 20)
    preview.box(21, 0, w - 42, h - 317)
    text.frame.size.width = preview.contentSize.width
    DialogActions(width: w, centerY: 27).leading([(reset, 98), (apply, 196)])
  }
  func show(_ visible: Bool) {
    area.isHidden = !visible
    apply.isHidden = !visible || inspector?.writable != true
    reset.isHidden = apply.isHidden
  }
  func load(_ ws: Workspace) {
    guard let panel = inspector, active else { return }
    show(true)
    if options.original != nil {
      refresh()
      return
    }
    panel.describe(L("options.loading"))
    panel.ready = false
    apply.isEnabled = false
    reset.isEnabled = false
    text.string = ""
    let version = panel.revision
    reader.load(ws, table: panel.shape) { [weak self, weak panel] response in
      guard let self, let panel, panel.revision == version, self.active,
        panel.panel.presented
      else { return }
      do {
        let (server, existing) = try response.get()
        guard let existing else { throw PierError(L("options.missingTable")) }
        self.configure(server, existing)
      } catch {
        panel.describe(error.localizedDescription, error: true)
      }
    }
  }
  func configure(_ server: MySQLCatalog, _ old: TableOptions) {
    guard let panel = inspector else { return }
    options.configure(server, existing: old, editable: panel.writable)
    refresh()
  }
  func refresh() {
    guard let panel = inspector, active, let server = options.server,
      let old = options.original
    else { return }
    panel.ready = true
    reset.isEnabled = dirty
    apply.isEnabled = false
    text.string = ""
    guard panel.writable else {
      panel.describe(L("structure.viewOnly"))
      text.string = panel.ddl
      return
    }
    guard dirty else {
      panel.describe(L("options.unchanged"))
      text.string = "-- " + L("options.unchanged")
      return
    }
    do {
      let converting = options.convert.state == .on
      text.string = try options.value.alter(
        panel.shape, server: server, original: old, convert: converting)
      apply.isEnabled = true
      panel.describe(L(converting ? "options.convertWarn" : "structure.preview"))
      if converting { panel.status.textColor = .systemOrange }
    } catch { panel.describe(error.localizedDescription, error: true) }
  }
  func canDiscard() -> Bool {
    !dirty || alert(L("options.discard"), confirm: L("field.remove"))
  }
  @objc func revert() {
    guard let server = options.server, let old = options.original, canDiscard() else { return }
    configure(server, old)
  }
  @objc func accept() {
    guard active else { return }
    refresh()
    guard apply.isEnabled else { return }
    let sql = text.string
    inspector?.recheckDefinition { [weak self] owner in
      guard let self, self.active, SQL.sameName(self.text.string, sql), self.dirty else {
        owner.describe(L("inline.newer"), error: true)
        return
      }
      owner.saveStructure(sql, applyingOptions: true)
    }
  }
}
