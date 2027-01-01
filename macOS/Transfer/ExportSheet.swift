import AppKit

extension QueryPane {
  var canExportPreview: Bool {
    previewActive && mode == "classic.table_data" && tableSnapshot != nil
      && !previewLoading && !gridEditing.pending
  }

  func exportPreview(as selected: ResultFormat?) {
    guard let parent = window, parent.attachedSheet == nil, canExportPreview,
      let snapshot = tableSnapshot else { return }
    let sheet = ExportSheet(self, selected: selected ?? .csv, previewPage: snapshot)
    exportSheet = sheet
    parent.beginSheet(sheet.panel) { [weak self] _ in self?.exportSheet = nil }
  }

  func exportRows(as selected: ResultFormat = .csv) {
    guard let parent = window, parent.attachedSheet == nil else { return }
    if previewActive && mode == "classic.table_data" {
      exportPreview(as: selected)
      return
    }
    guard canUseGrid else {
      notice(L("ui.query_results"), L("classic.no_result"))
      return
    }
    let sheet = ExportSheet(self, selected: selected)
    exportSheet = sheet
    parent.beginSheet(sheet.panel) { [weak self] _ in self?.exportSheet = nil }
  }
}

/// The surface is stable while the helper publishes other tabs' results.
/// A scope never silently switches from selected rows to the whole page.
final class ExportSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
  private let source: ResultPage, names: [String], lite: Bool, typed: Bool, truncated: Bool
  private let filtered: Cells, selected: Cells, originalPage: Cells
  private let pages: Int, total: Int
  private var generated: IndexSet
  private var missingSchema: Bool
  private(set) var included: IndexSet
  private(set) var savedRows: Int?
  private(set) var transfer: Progress?
  private var monitor: Timer?

  let panel = NSPanel(
    contentRect: .init(x: 0, y: 0, width: 836, height: 536),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  let root = Panel(Design.canvas), header = Panel(Design.surface),
    footer = Panel(.windowBackgroundColor)
  private let sidebar = Panel(Design.surface)
  let title = label("", InterfaceType.panelTitle, .semibold),
    detail = label("", InterfaceType.caption)
  let format = NSSegmentedControl(
    labels: ResultFormat.allCases.map(\.rawValue), trackingMode: .selectOne, target: nil,
    action: nil)
  let scope: NSPopUpButton, target: NSTextField
  let scopeTitle = label(L("ui.scope"), 12, .medium), optionTitle = label("", 12, .medium)
  let delimiter = popup([
    FileDelimiter.comma.title, FileDelimiter.semicolon.title, FileDelimiter.pipe.title,
  ])
  let endings = popup(["CRLF", "LF"])
  let headerRow = NSButton(checkboxWithTitle: L("file.header"), target: nil, action: nil)
  let bom = NSButton(checkboxWithTitle: "UTF-8 BOM", target: nil, action: nil)
  let all = NSButton(checkboxWithTitle: L("file.columns"), target: nil, action: nil)
  let columns = NSTableView()
  lazy var columnScroll = scrollPane(columns, horizontal: false)
  let preview = PreviewGrid()
  let previewTitle = label("", 11.5, .medium)
  let hint = NSTextField(wrappingLabelWithString: "")
  let message = label("", 11.5)
  let progress = NSProgressIndicator()
  lazy var chooseFile = NSButton(
    title: L("ui.choose_file"), target: self, action: #selector(choose))
  lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(close))

  init(_ tab: QueryPane, selected initialFormat: ResultFormat = .csv, previewPage: TablePreview? = nil) {
    lite = tab.profile.lite
    if let page = previewPage {
      source = page.source
      names = page.columns
      typed = page.typed
      truncated = false
      pages = 1
      total = page.rows.count
      missingSchema = page.request.shape.view || page.fields.count != page.columns.count
      generated = IndexSet(page.fields.indices.filter {
        FieldRule(page.fields[$0], primary: false, lite: page.request.shape.lite)?.generated == true
      })
      selected = tab.preview.table.selectedRowIndexes.compactMap {
        page.rows.indices.contains($0) ? page.rows[$0] : nil
      }
      filtered = page.rows
      originalPage = page.rows
      included = IndexSet(tab.preview.table.tableColumns.compactMap {
        $0.isHidden ? nil : Int($0.identifier.rawValue)
      })
      target = field(page.request.shape.table)
    } else {
      source = tab.resultPage
      names = tab.cols
      typed = tab.typedPage
      truncated = tab.resultTruncated
      pages = tab.pages
      total = tab.resultRows
      missingSchema = tab.tableResult && !tab.isView && !tab.baseTableMetadata
      generated = tab.baseTableMetadata ? tab.generatedColumns : []
      selected = tab.selectedRows
      filtered = tab.display
      originalPage = tab.rows
      included = !tab.grid.cellColumns.isEmpty && !selected.isEmpty
        ? tab.grid.cellColumns : IndexSet(tab.cols.indices)
      target = field(tab.tableName)
    }
    var choices = [
      "\(L("ui.filtered_page")) · \(filtered.count.formatted())",
      "\(L("ui.selected_rows")) · \(selected.count.formatted())",
    ]
    if previewPage == nil { choices.append("\(L("ui.all_cached_pages")) · \(total.formatted())") }
    scope = popup(choices)
    super.init()
    title.stringValue = L("ui.export_results").trimmingCharacters(
      in: CharacterSet(charactersIn: "…"))
    detail.stringValue = [tab.profile.str("name"), tab.dbName, tab.caption].filter { !$0.isEmpty }
      .joined(separator: "   /   ")
    detail.textColor = Design.muted
    detail.alignment = .right
    detail.lineBreakMode = .byTruncatingMiddle
    detail.toolTip = detail.stringValue
    panel.title = title.stringValue
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 760, height: 480)
    header.edges = .minYEdge
    footer.edges = .maxYEdge
    sidebar.edges = .maxXEdge
    panel.contentView = root
    let initial = initialFormat == .sql && (!typed || missingSchema) ? .csv : initialFormat
    format.selectedSegment = ResultFormat.allCases.firstIndex(of: initial) ?? 0
    format.segmentStyle = .rounded
    format.setAccessibilityLabel(L("ui.format_2"))
    configureSQL()
    scope.autoenablesItems = false
    scope.item(at: 1)?.isEnabled = !selected.isEmpty
    if !selected.isEmpty { scope.selectItem(at: 1) }
    scope.setAccessibilityLabel(L("ui.scope"))
    delimiter.setAccessibilityLabel(L("file.separator"))
    endings.setAccessibilityLabel(L("file.newline"))
    target.setAccessibilityLabel(L("ui.sql_target"))
    target.delegate = self
    for control: NSControl in [format, scope, delimiter, endings, headerRow, bom] {
      control.target = self
      control.action = #selector(update)
    }
    headerRow.state = .on
    all.allowsMixedState = true
    all.target = self
    all.action = #selector(toggleAll)
    all.font = .systemFont(ofSize: 12, weight: .medium)
    columns.style = .fullWidth
    columns.headerView = nil
    columns.backgroundColor = .clear
    columns.rowHeight = 25
    columns.selectionHighlightStyle = .none
    columns.setAccessibilityLabel(L("file.columns"))
    columns.delegate = self
    columns.dataSource = self
    let column = NSTableColumn(identifier: .init("column"))
    column.width = 195
    column.resizingMask = .autoresizingMask
    columns.addTableColumn(column)
    columnScroll.drawsBackground = false
    columnScroll.borderType = .noBorder
    hint.font = .systemFont(ofSize: 11.5)
    hint.textColor = Design.muted
    previewTitle.textColor = Design.muted
    message.lineBreakMode = .byTruncatingTail
    progress.style = .bar
    progress.isIndeterminate = false
    progress.isHidden = true
    chooseFile.bezelStyle = .rounded
    cancel.bezelStyle = .rounded
    chooseFile.useLocalKey("\r")
    cancel.useLocalKey("\u{1b}")
    header.add(title, detail, format)
    footer.add(message, progress, chooseFile, cancel)
    sidebar.add(all, columnScroll)
    root.add(
      header, sidebar, scopeTitle, scope, optionTitle, target, delimiter, endings, headerRow, bom,
      hint, previewTitle, preview.boxView, footer)
    root.onResize = { [weak self] in self?.layout() }
    layout()
    update()
  }

  private var kind: ResultFormat { ResultFormat.allCases[max(0, format.selectedSegment)] }
  private func configureSQL() {
    let index = ResultFormat.allCases.firstIndex(of: .sql)!
    format.setEnabled(typed && !missingSchema, forSegment: index)
    format.setToolTip(missingSchema ? L("file.sqlSchema") : nil, forSegment: index)
  }

  func receivedFields(_ tab: QueryPane) {
    guard missingSchema, source == tab.resultPage, tab.baseTableMetadata else { return }
    missingSchema = false
    generated = tab.generatedColumns
    configureSQL()
    if transfer == nil { update() }
  }

  private var indexes: IndexSet { kind == .sql ? included.subtracting(generated) : included }
  private var visible: Cells { scope.indexOfSelectedItem == 1 ? selected : filtered }
  private var count: Int { scope.indexOfSelectedItem == 2 ? total : visible.count }
  private var destination: String {
    target.stringValue
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let x: CGFloat = 217
    let width = w - x - 20
    header.box(0, h - 88, w, 88)
    title.box(20, 51, 225, 22)
    detail.box(252, 52, w - 272, 18)
    let segmentWidth = (w - 54) / CGFloat(format.segmentCount)
    for i in 0..<format.segmentCount { format.setWidth(segmentWidth, forSegment: i) }
    format.box(17, 10, w - 34, 31)
    footer.box(0, 0, w, 57)
    sidebar.box(0, 57, 198, h - 145)
    columnScroll.box(3, 4, 193, h - 192)
    columns.tableColumns.first?.width = max(120, columnScroll.contentSize.width - 4)
    // A full-width table still insets its cell views inside the scroll view.
    let leading = columns.numberOfRows == 0
      ? columnScroll.frame.minX
      : columns.convert(columns.frameOfCell(atColumn: 0, row: 0), to: sidebar).minX
    all.box(leading, h - 182, columnScroll.frame.maxX - leading, 24)
    scopeTitle.box(x, h - 132, 92, 20)
    scope.box(x + 94, h - 136, min(width - 94, 342), 28)
    optionTitle.box(x, h - 170, 92, 20)
    target.box(x + 96, h - 173, width - 96, 25)
    delimiter.box(x + 94, h - 174, 142, 28)
    endings.box(x + (kind == .tsv ? 94 : 239), h - 174, 96, 28)
    headerRow.box(x + 96, h - 204, 188, 23)
    bom.box(x + 292, h - 204, 136, 23)
    let start = h - (kind.delimited ? 246 : kind == .sql ? 216 : 182)
    hint.box(x, start, width, 36)
    previewTitle.box(x, start - 29, width, 20)
    preview.boxView.box(x, 74, width, start - 110)
    let edge = DialogActions(width: w, centerY: 28).trailing([(cancel, 95), (chooseFile, 114)])
    let available = edge - 18 - DialogActions.gap
    progress.box(18, 8, available, 9)
    message.box(18, 19, available, 20)
  }

  func numberOfRows(in tableView: NSTableView) -> Int { names.count }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard names.indices.contains(row) else { return nil }
    let id = NSUserInterfaceItemIdentifier("toggle")
    let toggle =
      tableView.makeView(withIdentifier: id, owner: self) as? NSButton
      ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleColumn))
    toggle.identifier = id
    toggle.tag = row
    toggle.title = names[row]
    toggle.toolTip = kind == .sql && generated.contains(row) ? L("row.generatedHint") : names[row]
    toggle.cell?.lineBreakMode = .byTruncatingMiddle
    toggle.state = indexes.contains(row) ? .on : .off
    toggle.isEnabled = transfer == nil && !(kind == .sql && generated.contains(row))
    return toggle
  }
  @objc func toggleColumn(_ sender: NSButton) {
    if sender.state == .on { included.insert(sender.tag) } else { included.remove(sender.tag) }
    update()
  }
  @objc func toggleAll() {
    let selectable = IndexSet(names.indices).subtracting(kind == .sql ? generated : [])
    included = indexes == selectable ? [] : selectable
    update()
  }

  func controlTextDidChange(_ obj: Notification) { update() }
  func settings() -> ResultFile {
    let table =
      destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || destination.utf8.contains(0) ? "" : SQL.ident(destination)
    var file = ResultFile(kind, columns: indexes.map { names[$0] }, target: table, lite: lite)
    if kind == .csv {
      file.delimiter =
        [FileDelimiter.comma, .semicolon, .pipe][max(0, delimiter.indexOfSelectedItem)]
    }
    file.header = headerRow.state == .on
    file.crlf = endings.indexOfSelectedItem == 0
    file.bom = bom.state == .on
    return file
  }

  @objc func update() {
    let allowed = names.count - (kind == .sql ? generated.count : 0)
    let active = indexes
    all.state = active.isEmpty ? .off : active.count == allowed ? .on : .mixed
    all.title = L("file.columns") + "   \(active.count) / \(allowed)"
    columns.reloadData()
    optionTitle.isHidden = !kind.delimited && kind != .sql
    optionTitle.stringValue = L(
      kind == .sql ? "ui.sql_target" : kind == .csv ? "file.separator" : "file.newline")
    target.isHidden = kind != .sql
    delimiter.isHidden = kind != .csv
    for item in [headerRow, bom, endings] { item.isHidden = !kind.delimited }
    layout()
    let info: String
    switch kind {
    case .csv, .tsv: info = L("file.csvSafety")
    case .sql: info = L("file.sqlNote")
    case .spreadsheet: info = L("file.sheetNote")
    default: info = L("file.dataNote")
    }
    hint.stringValue = info
    hint.toolTip = info
    let sample = scope.indexOfSelectedItem == 2 ? originalPage : visible
    let first = Array(active.prefix(40))
    previewTitle.stringValue = L(
      "file.samplePage", ["page": String(source.page + 1), "n": String(min(20, sample.count))])
    if active.count > first.count { previewTitle.stringValue += " · " + L("file.firstColumns") }
    preview.set([
      "columns": first.map { names[$0] },
      "rows": sample.prefix(20).map { row in first.map { row[$0] } },
    ])
    let infoText = L("file.exportStats", ["rows": count.formatted(), "cols": String(active.count)])
    message.stringValue =
      truncated
      ? L("file.clipped") + " · " + infoText
      : infoText + " · " + L("file.sensitive")
    message.textColor = truncated ? .systemOrange : Design.muted
    chooseFile.isEnabled = true
    do {
      if kind == .sql && missingSchema { throw PierError(L("file.sqlSchema")) }
      _ = try settings().start()
      if kind == .sql && count == 0 { throw PierError(L("ui.a_destination_table_and_rows_are")) }
    } catch {
      message.stringValue = error.localizedDescription
      message.textColor = .systemRed
      chooseFile.isEnabled = false
    }
    message.toolTip = message.stringValue
  }
}

extension ExportSheet {
  @objc func choose() {
    guard transfer == nil, chooseFile.isEnabled, panel.attachedSheet == nil else { return }
    let dialog = NSSavePanel()
    let base = destination.isEmpty ? "SQLPier" : destination
    dialog.nameFieldStringValue =
      String(base.prefix(100)).replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: ":", with: "-") + "." + kind.suffix
    dialog.beginSheetModal(for: panel) { [weak self] response in
      guard response == .OK, let url = dialog.url else { return }
      self?.save(to: url)
    }
  }

  func save(to url: URL) {
    guard transfer == nil, chooseFile.isEnabled, kind != .sql || (typed && !missingSchema) else {
      return
    }
    let whole = scope.indexOfSelectedItem == 2
    let request = ResultExport(
      source: source, names: names, indexes: indexes,
      snapshot: whole ? [] : visible, typed: typed, allPages: whole ? pages : nil, expected: count,
      truncated: truncated)
    let file = settings()
    let output: AtomicOutput
    do { output = try AtomicOutput(url) } catch {
      message.stringValue = error.localizedDescription
      message.toolTip = message.stringValue
      message.textColor = .systemRed
      return
    }
    let token = Progress(totalUnitCount: Int64(count))
    transfer = token
    savedRows = nil
    setBusy(true)
    monitor = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      self?.tick()
    }
    tick()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try request.write(file, to: output, progress: token) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.transfer === token else { return }
        self.transfer = nil
        self.monitor?.invalidate()
        self.monitor = nil
        self.setBusy(false)
        switch result {
        case .success(let rows):
          self.savedRows = rows
          self.message.stringValue = L(
            "file.saved", ["name": url.lastPathComponent, "n": rows.formatted()])
          self.message.textColor = Design.positive
          self.cancel.title = L("ui.close")
          self.cancel.refreshLocalHint()
        case .failure(is CancellationError):
          self.message.stringValue = L("large.cancelled")
          self.message.textColor = Design.muted
        case .failure(let error):
          self.message.stringValue = error.localizedDescription
          self.message.textColor = .systemRed
        }
        self.message.toolTip = self.message.stringValue
      }
    }
  }
  private func tick() {
    guard let transfer else { return }
    progress.doubleValue = 100 * transfer.fractionCompleted
    message.stringValue =
      transfer.isCancelled
      ? L("file.stopping")
      : L(
        "file.saving",
        ["done": transfer.completedUnitCount.formatted(), "total": count.formatted()])
  }
  private func setBusy(_ active: Bool) {
    for control: NSControl in [
      scope, format, delimiter, target, endings, bom, headerRow, all, chooseFile,
    ] {
      control.isEnabled = !active
    }
    cancel.title = L("ui.cancel")
    cancel.refreshLocalHint()
    progress.isHidden = !active
    columns.reloadData()
    message.textColor = Design.muted
  }
  @objc func close() {
    guard panel.attachedSheet == nil else { return }
    if let transfer {
      transfer.cancel()
      tick()
      return
    }
    panel.sheetParent?.endSheet(panel)
  }
}
