import AppKit

/// Resolves just the current database or the named table. Ignore a response
/// from a replaced editor, an older refresh, or a changed connection profile.
final class OptionReader {
  typealias ResultBlock = (Result<(MySQLCatalog, TableOptions?), Error>) -> Void
  private var request = 0
  func load(_ ws: Workspace, table: TableShape? = nil, then complete: @escaping ResultBlock) {
    guard !ws.profile.lite else { return }
    request += 1
    let ticket = request
    let db = ws.database
    let profile = ws.profile
    func fetch(_ part: SchemaPart, _ sql: String, _ receive: @escaping (Cells) throws -> Void) {
      let completeRead: SchemaStore.Reply = { [weak self, weak ws] response in
        guard let self, self.request == ticket else { return }
        guard let ws, SQL.sameName(ws.database, db), ws.profile.str("id") == profile.str("id"),
          ws.profile.num("revision") == profile.num("revision")
        else {
          complete(.failure(PierError(L("structure.changed"))))
          return
        }
        do {
          guard let result = try response.get() as? Object, !result.flag("truncated") else {
            throw PierError(L("ui.truncated"))
          }
          if !result.str("error").isEmpty { throw PierError(displayError(result.str("error"))) }
          try receive(result.rows)
        } catch { complete(.failure(error)) }
      }
      if let table, profile.num("schemaRead") == 1 {
        // AUTO_INCREMENT 和编码目录不能复用历史值，只复用无事务的连接。
        ws.readPart(part, shape: table, sql: sql, live: true,
          valid: { [weak self] in self?.request == ticket }, completeRead)
        return
      }
      #if SQLPIER_UI_TESTS
        let send = ws.catalogSender ?? RPC.send
      #else
        let send = RPC.send
      #endif
      send(["op": "query", "id": profile.executionID, "revision": profile.num("revision"), "sql": sql], completeRead)
    }
    fetch(.encodings, MySQLCatalog.query(db)) { data in
      let catalog = try MySQLCatalog(rows: data)
      if let table {
        guard SQL.sameName(db, table.database) && !table.view && !table.lite else {
          throw PierError(L("structure.changed"))
        }
        fetch(.options, TableOptions.query(table)) { rows in
          complete(.success((catalog, try TableOptions.existing(rows, server: catalog))))
        }
      } else {
        complete(.success((catalog, nil)))
      }
    }
  }
}

final class EncodingControls: NSObject {
  let charset = popup([]), collation = popup([])
  var changed: (() -> Void)?
  private var server: MySQLCatalog?
  private var names = [String](), rules = [String]()
  private var enabled = true
  private var activeCharset = ""
  private var inheritedCollation: String?
  var value: CharacterOptions {
    let i = charset.indexOfSelectedItem
    let j = collation.indexOfSelectedItem
    return CharacterOptions(
      charset: names.indices.contains(i) ? names[i] : "",
      collation: rules.indices.contains(j) ? rules[j] : "")
  }

  override init() {
    super.init()
    charset.target = self
    charset.action = #selector(selectCharset)
    collation.target = self
    collation.action = #selector(selectCollation)
    charset.setAccessibilityLabel(L("options.charset"))
    collation.setAccessibilityLabel(L("options.collation"))
    set(nil, value: CharacterOptions(), inherit: L("options.table"))
  }

  func set(_ server: MySQLCatalog?, value: CharacterOptions, inherit: String?, enabled: Bool = true,
           inheritedCollation: String? = nil) {
    self.inheritedCollation = inheritedCollation
    self.server = server
    self.enabled = enabled
    names = server?.charsets ?? []
    if inherit != nil { names.insert("", at: 0) }
    charset.removeAllItems()
    charset.addItems(withTitles: names.map { $0.isEmpty ? inherit ?? "" : $0 })
    charset.selectItem(at: names.firstIndex(of: value.charset) ?? 0)
    charset.isEnabled = enabled && server != nil
    setRules(value.collation)
  }

  private func setRules(_ current: String) {
    let name = value.charset
    activeCharset = name
    rules = [""] + (server?.collations[name] ?? [])
    let defaultName = server?.defaults[name]
    let caption = (name.isEmpty ? inheritedCollation : nil)
      ?? defaultName.map { L("options.auto") + " · " + $0 } ?? L("options.auto")
    collation.removeAllItems()
    collation.addItems(withTitles: [caption] + rules.dropFirst())
    collation.selectItem(at: rules.firstIndex(of: current) ?? 0)
    collation.isEnabled = enabled && !name.isEmpty && rules.count > 1
    charset.toolTip = charset.titleOfSelectedItem
    collation.toolTip = collation.titleOfSelectedItem
  }
  @objc func selectCharset() {
    guard value.charset != activeCharset else { return }
    setRules("")
    changed?()
  }
  @objc func selectCollation() {
    collation.toolTip = collation.titleOfSelectedItem
    changed?()
  }
}

/// The same controls are embedded in CREATE and ALTER, with a compact
/// always-visible header and a separate area for storage options.
final class TableOptionControls: NSObject, NSTextFieldDelegate {
  let header = Panel(Design.surface), body = Panel(Design.canvas)
  let engine = popup([]), encoding = EncodingControls()
  let engineName = label(L("options.engine"), 12, .medium)
  let charsetName = label(L("options.charset"), 12, .medium)
  let ruleName = label(L("options.collation"), 12, .medium)
  let note = label("", 11.5),
    convert = NSButton(checkboxWithTitle: L("options.convert"), target: nil, action: nil)
  let format = popup([]), nextID = field(), comment = field("", L("options.commentHint"))
  let minimum = field(), maximum = field(), average = field(), checksum = popup([]),
    delayed = popup([])
  let subtitle = label(L("options.advanced"), 12, .semibold), guidance = label("", 11)
  let labels = [
    "options.format", "options.nextID", "options.comment", "options.min", "options.max",
    "options.avg", "options.checksum", "options.delay",
  ].map { label(L($0), 12, .medium) }
  private(set) var server: MySQLCatalog?
  private(set) var original: TableOptions?
  private var engines = [String](), formats = [String]()
  private var activeEngine = ""
  private var editable = true
  private var hasAuto = false
  var changed: (() -> Void)?
  var enabled: Bool { editable && server != nil }
  var effectiveEngine: String {
    if engines.indices.contains(engine.indexOfSelectedItem),
      !engines[engine.indexOfSelectedItem].isEmpty
    {
      return engines[engine.indexOfSelectedItem]
    }
    return server?.engine ?? ""
  }
  var value: TableOptions {
    func read(_ item: NSPopUpButton) -> String {
      item.indexOfSelectedItem > 0 ? String(item.indexOfSelectedItem - 1) : ""
    }
    return TableOptions(
      engine: engines.indices.contains(engine.indexOfSelectedItem)
        ? engines[engine.indexOfSelectedItem] : "",
      encoding: encoding.value, comment: comment.stringValue,
      format: formats.indices.contains(format.indexOfSelectedItem)
        ? formats[format.indexOfSelectedItem] : "",
      nextID: hasAuto ? nextID.stringValue : "", minimum: minimum.stringValue,
      maximum: maximum.stringValue,
      average: average.stringValue, checksum: read(checksum), delayed: read(delayed))
  }

  override init() {
    super.init()
    header.edges = .minYEdge
    header.add(engineName, engine, charsetName, encoding.charset, ruleName, encoding.collation)
    body.add(
      note, convert, format, nextID, comment, minimum, maximum, average, checksum, delayed,
      subtitle, guidance)
    let controls: [NSControl] = [
      format, nextID, comment, minimum, maximum, average, checksum, delayed,
    ]
    for (caption, control) in zip(labels, controls) {
      body.addSubview(caption)
      control.setAccessibilityLabel(caption.stringValue)
      if let f = control as? NSTextField { f.delegate = self }
    }
    for (field, name) in [
      (minimum, "MIN_ROWS"), (maximum, "MAX_ROWS"), (average, "AVG_ROW_LENGTH"),
    ] {
      field.placeholderString = L("options.auto")
      field.toolTip = name
    }
    for menu in [delayed, checksum] {
      menu.addItems(withTitles: [L("options.auto"), L("options.disabled"), L("options.enabled")])
    }
    comment.toolTip = L("options.commentHint")
    nextID.placeholderString = L("options.auto")
    nextID.toolTip = L("options.nextHint")
    engine.setAccessibilityLabel(engineName.stringValue)
    engine.target = self
    engine.action = #selector(engineChanged)
    for control: NSControl in [format, convert, checksum, delayed] {
      control.target = self
      control.action = #selector(change)
    }
    encoding.changed = { [weak self] in self?.change() }
    header.onResize = { [weak self] in self?.layoutHeader() }
    body.onResize = { [weak self] in self?.layoutBody() }
    configure(nil)
  }

  func awaitReadback() {
    server = nil
    original = nil
    for control: NSControl in [engine, encoding.charset, encoding.collation, convert, format, nextID,
      comment, minimum, maximum, average, checksum, delayed] {
      control.isEnabled = false
    }
  }
  func configure(_ server: MySQLCatalog?, existing: TableOptions? = nil, editable: Bool = true) {
    self.server = server
    original = existing
    self.editable = editable
    let base = existing ?? TableOptions()
    engines = server?.engines ?? []
    if existing == nil { engines.insert("", at: 0) }
    let defaultEngine =
      (server?.engine.isEmpty == false ? server?.engine : nil) ?? L("options.server")
    engine.removeAllItems()
    engine.addItems(
      withTitles: engines.map { $0.isEmpty ? L("options.auto") + " · " + defaultEngine : $0 })
    engine.selectItem(at: engines.firstIndex(of: base.engine) ?? 0)
    let db = server?.database ?? CharacterOptions()
    let inherit = db.charset.isEmpty ? L("options.schema") : L("options.auto") + " · " + db.charset
    encoding.set(
      server, value: base.encoding, inherit: existing == nil ? inherit : nil, enabled: editable)
    if existing == nil && !db.collation.isEmpty {
      encoding.collation.toolTip = L("options.schema") + " · " + db.collation
    }
    comment.stringValue = base.comment
    nextID.stringValue = base.nextID
    minimum.stringValue = base.minimum
    maximum.stringValue = base.maximum
    average.stringValue = base.average
    for (control, item) in [(checksum, base.checksum), (delayed, base.delayed)] {
      control.selectItem(at: item == "0" ? 1 : item == "1" ? 2 : 0)
      control.item(at: 0)?.isHidden = !item.isEmpty
    }
    convert.isHidden = existing == nil
    convert.state = .off
    for control: NSControl in [engine, convert, comment, minimum, maximum, average] {
      control.isEnabled = enabled
    }
    updateAuto(!base.nextID.isEmpty)
    updateFormat(base.format)
    updateHelp()
    layoutHeader()
    layoutBody()
  }
  func updateAuto(_ available: Bool) {
    hasAuto = available
    nextID.isEnabled = enabled && available
    nextID.toolTip = L(available ? "options.nextHint" : "options.notPrimary")
  }
  private func updateFormat(_ selected: String) {
    activeEngine = effectiveEngine
    formats = [""] + TableOptions.formats(for: effectiveEngine)
    if !formats.contains(selected) { formats.append(selected) }
    format.removeAllItems()
    format.addItems(withTitles: [L("options.auto")] + formats.dropFirst())
    format.selectItem(at: formats.firstIndex(of: selected) ?? 0)
    format.isEnabled = enabled && formats.count > 1
    checksum.isEnabled = enabled && ["MYISAM", "ARIA"].contains(effectiveEngine.uppercased())
    delayed.isEnabled = enabled && effectiveEngine.uppercased() == "MYISAM"
    engine.toolTip = engine.titleOfSelectedItem
  }

  private func updateHelp() {
    let converting = convert.state == .on
    note.stringValue = L(
      converting
        ? "options.convertWarn" : (original == nil ? "options.inheritHint" : "options.defaultOnly"))
    note.textColor = converting ? .systemOrange : .secondaryLabelColor
    note.toolTip = note.stringValue
    guidance.stringValue = L("options.engineTip")
    guidance.textColor = .secondaryLabelColor
    guidance.toolTip = guidance.stringValue
  }

  @objc func engineChanged() {
    let selected = value.format
    let compatible =
      effectiveEngine == activeEngine
      || TableOptions.formats(for: effectiveEngine).contains(selected)
    let fallback = effectiveEngine == original?.engine ? original?.format ?? "" : ""
    updateFormat(compatible ? selected : fallback)
    for (control, item) in [(checksum, original?.checksum), (delayed, original?.delayed)]
    where !control.isEnabled {
      control.selectItem(at: item == "0" ? 1 : item == "1" ? 2 : 0)
    }
    change()
  }
  @objc func change() {
    updateHelp()
    changed?()
  }
  func controlTextDidChange(_ obj: Notification) { changed?() }

  func layoutHeader() {
    let w = header.bounds.width
    let h = header.bounds.height
    let first = floor((w - 62) * 0.27)
    let second = floor((w - 62) * 0.30)
    let x: CGFloat = 19
    let y = x + first + 12
    let z = y + second + 12
    for (caption, control, left, width) in [
      (engineName, engine, x, first),
      (charsetName, encoding.charset, y, second), (ruleName, encoding.collation, z, w - z - 19),
    ] {
      caption.box(left + 3, h - 23, width - 6, 18)
      control.box(left, h - 56, width, 30)
    }
  }
  func separateComment() {
    labels[2].isHidden = true
    comment.removeFromSuperview()
    comment.isEnabled = true
  }
  func layoutBody() {
    let w = body.bounds.width
    let h = body.bounds.height
    let gap: CGFloat = 16
    let x: CGFloat = 22
    let width = floor((w - 2 * x - 2 * gap) / 3)
    let y = x + width + gap
    let z = y + width + gap
    let headerY = h - 39
    convert.box(x, headerY + 4, 280, 25)
    let offset: CGFloat = convert.isHidden ? 0 : min(280, convert.intrinsicContentSize.width + 14)
    note.box(x + offset, headerY + 6, w - 2 * x - offset, 20)
    func place(_ index: Int, _ v: NSControl, _ left: CGFloat, _ b: CGFloat, _ width: CGFloat) {
      let size: CGFloat = min(116, max(56, ceil(labels[index].intrinsicContentSize.width) + 7))
      labels[index].box(left, b + 4, size, 19)
      let d: CGFloat = v is NSPopUpButton ? 3 : 0
      v.box(left + size - d, b - d / 2, width - size + 2 * d, 26 + d)
    }
    if comment.superview === body { place(2, comment, x, headerY - 30, w - 2 * x) }
    let top = headerY + (comment.superview === body ? 0 : 30)
    place(0, format, x, top - 67, width)
    place(1, nextID, y, top - 67, width)
    place(5, average, z, top - 67, width)
    subtitle.box(x, top - 101, 145, 21)
    guidance.box(x + 128, top - 100, w - x * 2 - 128, 19)
    place(3, minimum, x, top - 136, width)
    place(4, maximum, y, top - 136, width)
    place(6, checksum, z, top - 136, width)
    place(7, delayed, x, top - 173, width)
  }
}
