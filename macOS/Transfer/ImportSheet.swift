import AppKit
import UniformTypeIdentifiers

extension MainWindow {
  func importCSV() {
    guard let window, window.attachedSheet == nil, let active else { return }
    let dialog = NSOpenPanel()
    dialog.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .json, .xml, .plainText]
    dialog.beginSheetModal(for: window) { [weak self, weak active] response in
      guard response == .OK, let self, let ws = active, self.active === ws,
        let url = dialog.url
      else { return }
      self.openImport(url)
    }
  }

  func openImport(_ url: URL) {
    guard let window, window.attachedSheet == nil, let ws = active, let tab = ws.current else { return }
    if url.pathExtension.lowercased() == "sql" { runScript(url); return }
    do {
      let sheet = ImportSheet(ws, input: try TransferFile(url))
      importSheet = sheet
      sheet.panel.present(in: self, for: tab, retaining: sheet, page: .transfer, cancel: { [weak sheet] in
        sheet?.close()
      }, finished: { [weak self, weak sheet] _ in
        if self?.importSheet === sheet { self?.importSheet = nil }
      })
      sheet.start()
    } catch { notice(L("ui.import_failed"), error.localizedDescription) }
  }

  func chooseScript() {
    guard let window, window.attachedSheet == nil, let ws = active else { return }
    let picker = NSOpenPanel()
    picker.allowedContentTypes = [.plainText, UTType(filenameExtension: "sql") ?? .text]
    picker.beginSheetModal(for: window) { [weak self, weak ws] reply in
      guard reply == .OK, let self, let ws, self.active === ws, let url = picker.url else { return }
      self.runScript(url)
    }
  }

  func runScript(_ url: URL) {
    guard let ws = active, window?.attachedSheet == nil else { return }
    do {
      let source = TransferSource(script: try TransferFile(url), encoding: .auto, lite: ws.profile.lite)
      TransferPage(ws, source: source).show()
    } catch { notice(L("ui.open_failed"), error.localizedDescription) }
  }

}

/// One file snapshot and one target. Metadata reads are limited to the
/// requested table. Changing the target immediately invalidates its mapping.
final class ImportSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSComboBoxDataSource,
  NSComboBoxDelegate
{
  typealias Column = DelimitedImport.Column
  weak var workspace: Workspace?
  let database: String, lite: Bool
  private let inputFile: TransferFile
  private let format: ImportFormat
  private var streaming: Bool { inputFile.size >= TransferFile.inlineLimit }
  private var structured: StructuredStream?
  private var parseProgress: Progress?
  private let rowTag = field("row")
  private let rowTagLabel = label(L("dataRun.rowTag"), 11.5, .medium)
  lazy var run = NSButton(title: L("dataRun.review"), target: self, action: #selector(review))
  private var reader: CatalogReader?, pending: Progress?
  private var sequence = 0
  private var schemaRevision = 0
  private final class ColumnPicker: NSPopUpButton {
    var revision = -1
  }
  private(set) var tableName = ""
  private(set) var inputs: DelimitedImport?
  private(set) var targets: [Column] = []
  private var slots: [Int?] = []
  private(set) var mapping: [Int?] = []
  private var parseIssue: String?, tableIssue: String?
  private struct Mapping {
    let names: [String]
    let hasHeader: Bool
    let table: String
    let columns: [Column]
    let slots: [Int?]
    let choices: [Int?]
  }
  private var manual: Mapping?
  private var parsing = false
  private var suggested: [Node]?
  private var checkingTarget = false
  private var tables: [Node] { suggested ?? workspace?.nodes.first?.children ?? [] }
  let panel = ToolPanel(
    contentRect: .init(x: 0, y: 0, width: 888, height: 534),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  let root = Panel(Design.canvas), header = Panel(Design.surface), side = Panel(Design.surface)
  let footer = Panel(.windowBackgroundColor)
  let title = label("", InterfaceType.panelTitle, .semibold),
    file = label("", InterfaceType.caption),
    databaseLabel = label("", 12, .medium)
  let target = NSComboBox(), targetLabel = label(L("file.destinationTable"), 12, .medium)
  lazy var refresh = Button("", "arrow.clockwise", tip: L("file.reload")) { [weak self] in
    self?.forceReload()
  }
  let encoding = popup(FileEncoding.allCases.map(\.title))
  let delimiter = popup(FileDelimiter.allCases.map(\.title))
  let quote = popup(["\"", "'", L("file.noQuote")])
  let nulls = popup(["\\N", "NULL", L("file.unquoted"), L("file.emptyTokens")])
  let headerRow = NSButton(checkboxWithTitle: L("file.headerIn"), target: nil, action: nil)
  let skip = field("0")
  let policy: NSPopUpButton
  let help = NSTextField(wrappingLabelWithString: "")
  let labels = [
    "file.encoding", "file.separator", "file.quote", "file.nullAs", "file.skipFirst", "file.rules",
  ]
  .map { label(L($0), 11.5, .medium) }
  let mode = NSSegmentedControl(
    labels: [L("file.columnMap"), L("file.rowsView")],
    trackingMode: .selectOne, target: nil, action: nil)
  lazy var byName = NSButton(
    title: L("file.nameMatch"), target: self, action: #selector(matchNames))
  lazy var byPosition = NSButton(
    title: L("file.posMatch"), target: self, action: #selector(matchPosition))
  let table = NSTableView(), sample = PreviewGrid()
  lazy var grid = scrollPane(table, horizontal: false)
  let message = label("", 11.5, .medium)
  lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(close))
  lazy var open = NSButton(title: L("file.draft"), target: self, action: #selector(draft))
  init(_ ws: Workspace, input: TransferFile) {
    let url = input.url
    inputFile = input
    format = ImportFormat(file: url)
    workspace = ws
    database = ws.database
    lite = ws.profile.lite
    policy = popup(DelimitedImport.Policy.allCases.map { $0.title(lite: ws.profile.lite) })
    super.init()
    panel.title = format.title
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 812, height: 484)
    panel.contentView = root
    title.stringValue = panel.title
    file.stringValue =
      url.lastPathComponent + " · "
      + ByteCountFormatter.string(fromByteCount: input.size, countStyle: .file)
    file.toolTip = file.stringValue
    file.lineBreakMode = .byTruncatingMiddle
    databaseLabel.stringValue = [ws.profile.str("name"), database].filter { !$0.isEmpty }.joined(
      separator: "   /   ")
    databaseLabel.toolTip = databaseLabel.stringValue
    databaseLabel.alignment = .right
    databaseLabel.lineBreakMode = .byTruncatingMiddle
    file.textColor = Design.muted
    help.textColor = Design.muted
    help.font = .systemFont(ofSize: 11.5)
    header.edges = .minYEdge
    side.edges = .maxXEdge
    footer.edges = .maxYEdge
    header.add(title, file, databaseLabel)
    footer.add(message, cancel, open, run)
    side.add(rowTag, rowTagLabel)
    rowTag.isHidden = format != .xml
    rowTagLabel.isHidden = rowTag.isHidden
    rowTag.delegate = self
    rowTag.setAccessibilityLabel(rowTagLabel.stringValue)
    if format != .delimited {
      for item: NSView in [encoding, delimiter, quote, nulls, headerRow, skip] { item.isHidden = true }
      for item in labels.prefix(5) { item.isHidden = true }
    }
    run.isHidden = ws.profile.flag("readonly") || ws.profile.str("id") == "demo"
    open.isHidden = streaming
    panel.initialFirstResponder = target
    side.add(encoding, delimiter, quote, nulls, headerRow, skip, policy, help)
    for item in labels { side.addSubview(item) }
    root.add(
      header, footer, side, targetLabel, target, refresh, mode, byName, byPosition, grid,
      sample.boxView)
    target.usesDataSource = true
    target.dataSource = self
    target.delegate = self
    target.completes = true
    target.numberOfVisibleItems = 12
    target.setAccessibilityLabel(targetLabel.stringValue)
    target.target = self
    target.action = #selector(loadTarget)
    target.cell?.sendsActionOnEndEditing = true
    if let shape = ws.browserShape, !shape.view {
      target.stringValue = shape.table
    } else if let first = tables.first {
      target.stringValue = first.title
    }
    if url.pathExtension.lowercased() == "tsv" { delimiter.selectItem(at: 1) }
    headerRow.state = .on
    encoding.toolTip = L("file.detectTip")
    skip.cell?.sendsActionOnEndEditing = false
    skip.delegate = self
    for (label, control) in zip(
      labels, [encoding, delimiter, quote, nulls, skip, policy] as [NSControl])
    {
      control.setAccessibilityLabel(label.stringValue)
    }
    for control: NSControl in [encoding, delimiter, quote, nulls, headerRow, skip] {
      control.target = self
      control.action = #selector(parse)
    }
    mode.segmentStyle = .rounded
    mode.selectedSegment = 0
    for control: NSControl in [policy, mode] {
      control.target = self
      control.action = #selector(update)
    }
    for item in [byName, byPosition, open, cancel, run] { item.bezelStyle = .rounded }
    if !open.isHidden { open.useLocalKey("\r") }
    cancel.useLocalKey("\u{1b}")
    table.style = .fullWidth
    table.allowsColumnReordering = false
    table.usesAlternatingRowBackgroundColors = true
    table.rowHeight = 30
    table.headerView = GridHeader(frame: .init(x: 0, y: 0, width: 400, height: 24))
    table.intercellSpacing = NSSize(width: 0, height: 1)
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.setAccessibilityLabel(L("file.columnMap"))
    for (i, key) in ["file.input", "file.destination", "ui.type", "file.sample"].enumerated() {
      let c = NSTableColumn(identifier: .init(String(i)))
      c.title = L(key)
      c.headerCell = ColumnTitle(textCell: c.title)
      c.minWidth = 67
      table.addTableColumn(c)
    }
    table.dataSource = self
    table.delegate = self
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }

  private var formValues: [String] {
    let choices = [encoding, delimiter, quote, nulls, policy].map { String($0.indexOfSelectedItem) }
    return choices + [target.stringValue, skip.stringValue, rowTag.stringValue,
                      String(headerRow.state.rawValue)]
  }

  func start() {
    let initial = formValues
    panel.closeForm = { [weak self] in
      guard let self else { return .clean }
      if pending != nil || parsing || reader != nil || checkingTarget { return .busy }
      let values = formValues
      guard values != initial || manual != nil else { return .clean }
      return .form(values + mapping.map { String($0 ?? -1) })
    }
    loadTarget()
    parse()
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    header.box(0, h - 63, w, 63)
    title.box(18, 33, w * 0.58, 20)
    file.box(18, 11, w * 0.58, 18)
    databaseLabel.box(w * 0.60, 21, w * 0.40 - 21, 20)
    footer.box(0, 0, w, 56)
    var actions: [(NSButton, CGFloat)] = [(cancel, 86)]
    if !open.isHidden { actions.append((open, 131)) }
    if !run.isHidden { actions.append((run, 142)) }
    let edge = DialogActions(width: w, centerY: 28).trailing(actions)
    message.box(17, 19, edge - 17 - DialogActions.gap, 20)
    let height = h - 119
    side.box(0, 56, 269, height)
    let controls: [NSControl] = [encoding, delimiter, quote, nulls, skip, policy]
    for (i, control) in controls.enumerated() {
      let y = height - 42 - CGFloat(38 * i) - (i == 5 ? 44 : 0)
      labels[i].box(16, y + 4, 92, 20)
      control.box(106, y, 148, 27)
    }
    rowTagLabel.box(16, height - 38, 92, 20)
    rowTag.box(106, height - 42, 148, 27)
    headerRow.box(17, height - 226, 239, 22)
    if format == .delimited {
      help.box(17, 14, 235, height - 303)
    } else {
      let y = height - (format == .xml ? 84 : 42)
      labels[5].box(16, y + 4, 92, 20)
      policy.box(106, y, 148, 27)
      help.box(17, 14, 235, max(52, y - 29))
    }
    let x: CGFloat = 286
    let width = w - x - 18
    targetLabel.box(x, h - 106, 87, 21)
    target.box(x + 89, h - 110, width - 119, 29)
    refresh.box(w - 44, h - 110, 28, 28)
    mode.box(x - 2, h - 152, 237, 30)
    byName.box(w - 208, h - 155, 98, 34)
    byPosition.box(w - 114, h - 155, 102, 34)
    grid.box(x, 73, width, h - 235)
    sample.boxView.frame = grid.frame
    let available = max(420, grid.contentSize.width - 8)
    for (i, fraction) in [0.226, 0.294, 0.185, 0.295].enumerated() {
      table.tableColumns[i].width = floor(available * fraction)
    }
  }
}

extension ImportSheet {
  func numberOfItems(in comboBox: NSComboBox) -> Int { tables.count }
  func comboBox(_ comboBox: NSComboBox, objectValueForItemAt index: Int) -> Any? {
    tables.indices.contains(index) ? tables[index].title : nil
  }
  func comboBox(_ comboBox: NSComboBox, completedString string: String) -> String? {
    tables.first { $0.title.hasPrefix(string) }?.title
  }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    let i = target.indexOfSelectedItem
    guard tables.indices.contains(i) else { return }
    let name = tables[i].title
    DispatchQueue.main.async { [weak self] in
      guard let self, self.panel.presented, self.target.indexOfSelectedItem == i else {
        return
      }
      self.target.stringValue = name
      self.loadTarget()
    }
  }

  func controlTextDidChange(_ notification: Notification) {
    if let field = notification.object as? NSTextField,
      (field.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
    if notification.object as? NSComboBox === target {
      if !tableName.utf8.elementsEqual(target.stringValue.utf8) {
        clearTable()
        update()
      }
      let query = target.stringValue
      if let directory = workspace?.directory {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak directory] in
          guard let self, let directory, self.workspace?.directory === directory,
            SQL.sameName(self.target.stringValue, query)
          else { return }
          directory.service.suggestions(query) { [weak self, weak directory] tables, _ in
            guard let self, let directory, self.workspace?.directory === directory,
              SQL.sameName(self.target.stringValue, query)
            else { return }
            self.suggested = tables
            self.target.reloadData()
          }
        }
      }
    } else if notification.object as? NSTextField === skip || notification.object as? NSTextField === rowTag {
      sequence += 1
      let token = sequence
      parsing = true
      inputs = nil
      parseIssue = nil
      mapping = []
      update()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
        guard let self, self.sequence == token, self.panel.presented else { return }
        self.parse()
      }
    }
  }

  private func clearTable() {
    checkingTarget = false
    reader?.cancel()
    reader = nil
    tableIssue = nil
    tableName = ""
    schemaRevision += 1
    if inputs != nil { parseIssue = nil }
    targets = []
    slots = []
    mapping = []
  }

  @objc func loadTarget() {
    let table = target.stringValue
    guard let ws = workspace, SQL.sameName(ws.database, database), pending == nil else { return }
    if SQL.sameName(table, tableName) && (checkingTarget || reader != nil || !targets.isEmpty) {
      return
    }
    clearTable()
    guard !table.isEmpty && !table.utf8.contains(0) else {
      update()
      return
    }
    tableName = table
    if let directory = ws.directory {
      checkingTarget = true
      update()
      let version = schemaRevision
      directory.service.lookup(table) { [weak self, weak ws, weak directory] result in
        guard let self, let ws, let directory, ws.directory === directory,
          self.schemaRevision == version, SQL.sameName(ws.database, self.database),
          SQL.sameName(self.target.stringValue, table)
        else { return }
        self.checkingTarget = false
        switch result {
        case .success("table"):
          self.readColumns(ws, table: table)
          return
        case .success: self.tableIssue = L("file.noTable")
        case .failure(let error): self.tableIssue = error.localizedDescription
        }
        self.update()
      }
      return
    }
    readColumns(ws, table: table)
  }

  private func readColumns(_ ws: Workspace, table: String) {
    let task = ws.readerForCatalog(sql: ws.columnSQL(table), database: database)
    reader = task
    update()
    var fields = Cells()
    task.start { [weak self, weak task] rows, done, error in
      guard let self, let task, task === self.reader else { return }
      fields += rows
      guard done else { return }
      self.reader = nil
      guard error == nil, !fields.isEmpty else {
        self.tableIssue = error?.localizedDescription ?? L("file.noTable")
        self.update()
        return
      }
      do {
        (self.targets, self.slots) = try DelimitedImport.schema(fields, lite: self.lite)
        self.schemaRevision += 1
        self.restoreMapping()
      } catch {
        self.tableIssue = error.localizedDescription
        self.update()
      }
    }
  }
  @objc func forceReload() {
    clearTable()
    loadTarget()
  }

  private var options: DelimitedImport.Options {
    let quotes: [UInt8?] = [34, 39, nil]
    let markers: [String?] = ["\\N", "NULL", "", nil]
    return .init(
      delimiter: FileDelimiter.allCases[delimiter.indexOfSelectedItem],
      encoding: FileEncoding.allCases[encoding.indexOfSelectedItem], header: headerRow.state == .on,
      skip: Int(skip.stringValue) ?? -1, quote: quotes[quote.indexOfSelectedItem],
      nullToken: markers[nulls.indexOfSelectedItem])
  }

  @objc func parse() {
    guard pending == nil else { return }
    sequence += 1
    let token = sequence
    let file = inputFile, format = format, stream = streaming, tag = rowTag.stringValue
    let options = options
    parseProgress?.cancel()
    let progress = Progress(totalUnitCount: -1)
    parseProgress = progress
    structured = nil
    inputs = nil
    mapping = []
    parsing = true
    parseIssue = nil
    update()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { () throws -> (DelimitedImport, StructuredStream?) in
        if stream && format != .delimited {
          let records = try StructuredStream.scan(file, format: format, tag: tag, progress: progress)
          return (try records.preview(), records)
        }
        if stream {
          let reader = try DelimitedStream(file, options: options, progress: progress)
          guard let input = try reader.next(limit: 100) else { throw PierError(L("file.noRows")) }
          return (input, nil)
        }
        let data = try file.smallData()
        if progress.isCancelled { throw CancellationError() }
        if format == .delimited { return (try DelimitedImport(data: data, options: options), nil) }
        return (DelimitedImport(structured: try StructuredRows.read(data, format: format, rowTag: tag)), nil)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, token == self.sequence else { return }
        self.parsing = false
        do {
          (self.inputs, self.structured) = try result.get()
          self.restoreMapping()
        } catch {
          self.parseIssue = error.localizedDescription
          self.update()
        }
      }
    }
  }

  // Parsing and metadata may finish in either order. Neither may silently
  // replace a user's explicit skips and choices with a new name match.
  private func restoreMapping() {
    guard let inputs, !targets.isEmpty else {
      update()
      return
    }
    guard let manual else {
      matchNames()
      return
    }
    let sameTable =
      tableName.utf8.elementsEqual(manual.table.utf8) && slots == manual.slots
      && targets.elementsEqual(
        manual.columns,
        by: {
          $0.name.utf8.elementsEqual($1.name.utf8) && $0.type.utf8.elementsEqual($1.type.utf8)
        })
    if sameTable && inputs.hasHeader == manual.hasHeader
      && inputs.names.elementsEqual(manual.names, by: { $0.utf8.elementsEqual($1.utf8) })
    {
      mapping = manual.choices
      parseIssue = nil
    } else {
      mode.selectedSegment = 0
      mapping = Array(repeating: nil, count: inputs.names.count)
      parseIssue = L("file.mappingChanged")
    }
    update()
  }
  @objc func matchNames() {
    if inputs != nil { parseIssue = nil }
    manual = nil
    mapping = inputs?.mapping(to: targets, byName: true, slots: slots) ?? []
    update()
  }
  private func keepMapping() {
    guard let inputs else { return }
    parseIssue = nil
    manual = Mapping(
      names: inputs.names, hasHeader: inputs.hasHeader, table: tableName, columns: targets,
      slots: slots, choices: mapping)
  }
  @objc func matchPosition() {
    mapping = inputs?.mapping(to: targets, byName: false, slots: slots) ?? []
    keepMapping()
    update()
  }
  @objc func chooseColumn(_ picker: NSPopUpButton) {
    guard mapping.indices.contains(picker.tag) else { return }
    let i = picker.indexOfSelectedItem - 1
    mapping[picker.tag] = targets.indices.contains(i) ? i : nil
    keepMapping()
    update()
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int { mapping.count }
  func tableView(_ view: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let id = column?.identifier, let inputs, mapping.indices.contains(row) else { return nil }
    let selected = mapping[row].flatMap { targets.indices.contains($0) ? targets[$0] : nil }
    if id.rawValue == "1" {
      let picker = view.makeView(withIdentifier: id, owner: self) as? ColumnPicker ?? ColumnPicker()
      if picker.revision != schemaRevision {
        picker.identifier = id
        picker.font = .systemFont(ofSize: 12)
        picker.removeAllItems()
        picker.addItem(withTitle: L("file.skip"))
        for column in targets {
          picker.menu?.addItem(NSMenuItem(title: column.name, action: nil, keyEquivalent: ""))
        }
        picker.target = self
        picker.action = #selector(chooseColumn)
        picker.revision = schemaRevision
      }
      picker.tag = row
      picker.selectItem(at: (mapping[row] ?? -1) + 1)
      picker.isEnabled = !targets.isEmpty && pending == nil
      picker.setAccessibilityLabel(L("file.mapTo", ["name": inputs.names[row]]))
      return picker
    }
    let cell =
      view.makeView(withIdentifier: id, owner: self) as? ComparisonCell ?? ComparisonCell(id)
    switch id.rawValue {
    case "0":
      cell.set(
        inputs.names[row], color: selected == nil ? Design.muted : Design.text, emphasis: true)
    case "2":
      cell.set(
        selected?.type ?? "—", color: Design.muted, field: selected.map { FieldIcon.type($0.type) })
    default:
      let raw = inputs.rows[0][row]
      cell.set(
        raw.map { String($0.prefix(140)).replacingOccurrences(of: "\n", with: " ↵ ") } ?? "NULL",
        color: raw == nil ? .tertiaryLabelColor : Design.text, code: true)
    }
    return cell
  }
}

extension ImportSheet {
  private var method: DelimitedImport.Policy {
    DelimitedImport.Policy.allCases[policy.indexOfSelectedItem]
  }

  @objc func update() {
    open.isEnabled = false
    run.isEnabled = false
    let busy = pending != nil
    rowTag.isEnabled = !busy
    for control: NSControl in [
      encoding, delimiter, quote, nulls, headerRow, skip, policy, target, mode, refresh,
    ] {
      control.isEnabled = !busy
    }
    let preview = mode.selectedSegment == 1
    byName.isHidden = preview
    byPosition.isHidden = preview
    byName.isEnabled = !busy && inputs?.hasHeader == true && !targets.isEmpty
    byPosition.isEnabled = !busy && inputs != nil && !targets.isEmpty
    grid.isHidden = preview
    sample.boxView.isHidden = !preview
    table.reloadData()
    if preview, let parsed = inputs {
      let shown = parsed.rows.prefix(100).map { row in
        row.prefix(40).map { $0.map { $0 as Any } ?? NSNull() }
      }
      sample.set(["columns": Array(parsed.names.prefix(40)), "rows": shown])
    } else if inputs == nil {
      sample.set([:])
    }
    switch method {
    case .insert: help.stringValue = L("file.importNote")
    case .ignore: help.stringValue = L("file.ignoreNote")
    case .replace: help.stringValue = L("file.replaceNote")
    }
    if streaming { help.stringValue += "\n" + L(run.isHidden ? "dataRun.unavailable" : "dataRun.sample") }
    if preview, let inputs, inputs.names.count > 40 || inputs.rows.count > 100 {
      help.stringValue += "\n" + L("file.previewLimit")
    }
    help.textColor = method == .insert ? Design.muted : .systemOrange
    help.toolTip = help.stringValue
    message.textColor = Design.muted
    defer { message.toolTip = message.stringValue }
    if busy || parsing || reader != nil || checkingTarget {
      message.stringValue = L(
        busy ? "file.preparing" : parsing ? "file.reading" : "row.checkFields")
    } else if let error = parseIssue ?? tableIssue {
      message.stringValue = error
      message.textColor = .systemRed
    } else if let parsed = inputs, !targets.isEmpty,
      tableName.utf8.elementsEqual(target.stringValue.utf8)
    {
      do {
        let n = try parsed.matched(mapping, columns: targets).count
        message.stringValue = L(
          "file.mapped",
          [
            "n": parsed.rows.count.formatted(),
            "used": String(n), "skipped": String(mapping.count - n),
          ])
        if n < mapping.count { message.textColor = .systemOrange }
        open.isEnabled = !open.isHidden
        run.isEnabled = !run.isHidden
        if streaming { message.stringValue = L("dataRun.prefix") + " · " + message.stringValue }
      } catch {
        message.stringValue = error.localizedDescription
        message.textColor = .systemRed
      }
    } else {
      message.stringValue = L("file.noTable")
    }
  }

  @objc func review() {
    guard let ws = workspace, ws.owner?.active === ws, SQL.sameName(ws.database, database),
      let inputs, SQL.sameName(tableName, target.stringValue), !run.isHidden, run.isEnabled,
      panel.presented, pending == nil, !ws.profile.flag("readonly") else { return }
    if let directory = ws.directory, directory.service.knownKind(tableName) != "table" {
      forceReload()
      return
    }
    let shape = TableShape(database: database, table: tableName, lite: lite, view: false)
    let target = ImportTarget(shape: shape, columns: targets, mapping: mapping, policy: method)
    guard !streaming || format == .delimited || structured != nil else { return }
    let source = TransferSource(file: inputFile, target: target, input: inputs,
      stream: streaming && format == .delimited ? options : nil, structured: structured)
    TransferPage(ws, source: source).show()
  }

  @objc func draft() {
    guard let ws = workspace, ws.owner?.active === ws, SQL.sameName(ws.database, database),
      tableName.utf8.elementsEqual(target.stringValue.utf8), let inputs, open.isEnabled,
      let parent = panel.visibleWindow, panel.presented, pending == nil
    else { return }
    let directory = ws.directory
    if let directory, directory.service.knownKind(tableName) != "table" {
      forceReload()
      return
    }
    let tableName = tableName
    let database = database
    let lite = lite
    let columns = targets
    let mapping = mapping
    let policy = method
    let token = Progress(totalUnitCount: -1)
    pending = token
    update()
    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak parent, weak ws] in
      let result = Result {
        try inputs.sql(
          table: tableName, database: database, lite: lite, columns: columns,
          mapping: mapping, policy: policy, progress: token)
      }
      DispatchQueue.main.async { [weak self, weak parent, weak ws] in
        guard let self, let parent, self.panel.visibleWindow === parent, self.panel.presented, self.pending === token else {
          return
        }
        self.pending = nil
        do {
          guard let ws, ws.owner?.active === ws, SQL.sameName(ws.database, database),
            ws.directory === directory,
            directory == nil || directory?.service.knownKind(tableName) == "table"
          else {
            throw PierError(L("file.stale"))
          }
          let sql = try result.get()
          self.panel.finishTool()
          ws.newTab(sql: sql, title: L("file.importPreview"), draft: true)
        } catch {
          self.update()
          self.message.stringValue = error.localizedDescription
          self.message.toolTip = self.message.stringValue
          self.message.textColor = .systemRed
        }
      }
    }
  }
  @objc func close() {
    sequence += 1
    pending?.cancel()
    pending = nil
    clearTable()
    parseProgress?.cancel()
    panel.finishTool()
  }
}
