import AppKit

/// A cell rectangle and a set of whole rows have independent copy commands.
enum GridCopy {
  case cell
  case selection(Bool)
  case rows(Bool)
  case visible, name, names
}

extension NSMenu {
  /// Only offer a separate block action if the rectangle is distinct from
  /// the clicked cell and from the complete rows.
  func addGridCopies(
    selected: Int, visible: Int, block: Bool, cell: Bool, singleCell: Bool = false,
    formatted: ((ResultFormat) -> Void)? = nil, perform: @escaping (GridCopy) -> Void
  ) -> NSMenu {
    if block {
      entry("ui.copy_selection", "doc.on.doc") { perform(.selection(false)) }
    } else if cell {
      entry("grid.copyCell", "doc.on.doc") { perform(.cell) }
      if singleCell { items.last?.useHint("c", .command) }
    }
    let name = selected > 1 ? "grid.copyRows" : "grid.copyRow"
    entry(name, "rectangle.split.3x1", selected > 0, args: ["n": String(selected)]) {
      perform(.rows(false))
    }
    if let item = items.last {
      Shortcuts.shared.describe(item, as: "grid.copyWhole", contextual: true)
    }
    let partial = block || singleCell
    let header = partial ? "grid.copyBlockHeader" : "grid.copyRowsHeader"
    entry(header, "tablecells", selected > 0) {
      perform(partial ? .selection(true) : .rows(true))
    }
    if let item = items.last {
      Shortcuts.shared.describe(item, as: "ctx.copyWithNames", contextual: true)
    }
    if let formatted {
      entry("grid.copyMarkdown", "doc.text", selected > 0) { formatted(.markdown) }
    }
    let more = group("grid.moreCopy")
    if block && cell { more.entry("grid.copyCell") { perform(.cell) } }
    if partial { more.entry("grid.copyRowsHeader", "", selected > 0) { perform(.rows(true)) } }
    if visible > selected {
      more.entry("grid.copyVisible", args: ["n": String(visible)]) { perform(.visible) }
    }
    if let formatted {
      more.divide()
      more.entry("grid.copyJSON", "", selected > 0) { formatted(.json) }
    }
    more.divide()
    if cell { more.entry("grid.columnName") { perform(.name) } }
    more.entry("grid.columnNames") { perform(.names) }
    return more
  }
}

/// 菜单、报告确认框和异步读取都可能跨越一次刷新，不能只核对行号。
struct MarkdownSelection: Equatable {
  let page: ResultPage
  let generation: Int, version: Int, request: Int
  let rows: IndexSet, columns: IndexSet
  let previewOrder: [NSUserInterfaceItemIdentifier]?
  let previewColumn: Int?

  init(_ tab: QueryPane) {
    page = tab.resultPage
    generation = tab.generation
    version = tab.gridVersion
    request = tab.requestNumber
    previewColumn = tab.previewActive ? tab.preview.table.fieldColumn : nil
    if tab.previewActive {
      rows = tab.preview.table.selectedRowIndexes
      columns = []
      previewOrder = tab.preview.table.tableColumns.map(\.identifier)
    } else {
      rows = tab.grid.selectedRowIndexes
      columns = tab.grid.cellColumns
      previewOrder = nil
    }
  }
}

extension QueryPane {
  var previewActive: Bool {
    guard mode == "classic.table_data" || mode == "classic.info", let previewTarget,
      !preview.boxView.isHidden
    else { return false }
    if mode == "classic.table_data" {
      guard let request = tableBar.request, tableSnapshot?.request == request,
        tableBar.isCurrent(request)
      else { return false }
    }
    if mode == "classic.info" { return infoPane?.current == true }
    return SQL.sameName(browserShape?.target, previewTarget)
  }

  func copyFromFocusedGrid(headers: Bool, whole: Bool) {
    if previewActive && window?.firstResponder === preview.table {
      preview.copy(.rows(headers), column: nil)
    } else if window?.firstResponder === grid {
      copyBlock(headers: headers, scope: whole ? .rows : .selection)
    }
  }

  func copyGrid(_ operation: GridCopy, row: Int, column: Int, to board: NSPasteboard = .general) {
    guard canUseGrid, display.indices.contains(row), cols.indices.contains(column) else { return }
    switch operation {
    case .cell:
      withValues([display[row]], columns: [column], board: board) { _, rows in
        Self.publishText(cellText(rows[0][column]), to: board)
      }
    case .selection(let headers): copyBlock(headers: headers, to: board)
    case .rows(let headers): copyBlock(headers: headers, scope: .rows, to: board)
    case .visible: copyBlock(headers: false, scope: .visible, to: board)
    case .name: Self.publishText(cols[column], to: board)
    case .names: Self.publishText(cols.map(SQL.ident).joined(separator: ", "), to: board)
    }
  }

  static func publishText(_ text: String, to board: NSPasteboard) {
    let item = NSPasteboardItem()
    guard item.setString(text, forType: .string) else {
      notice(L("row.copyError"))
      return
    }
    board.clearContents()
    if !board.writeObjects([item]) { notice(L("row.copyError")) }
  }

  func addCompleteResult(_ menu: NSMenu) {
    guard canUseGrid else { return }
    if resultTruncated {
      menu.entry("grid.clipped", "", false) {}
      return
    }
    guard resultRows > 0, pages > 0 else { return }
    let group = menu.group("grid.all", args: ["n": resultRows.formatted()])
    for (key, kind, headers) in [
      ("grid.allTSV", ResultFormat.tsv, false), ("grid.allHeaders", .tsv, true),
      ("grid.allCSV", .csv, true), ("grid.allJSON", .json, false),
      ("grid.allMarkdown", .markdown, true),
    ] {
      group.entry(key) { [weak self] in self?.copyCachedResult(kind, headers: headers) }
    }
  }

  func copyCachedResult(_ kind: ResultFormat, headers: Bool, to board: NSPasteboard = .general) {
    guard canUseGrid, !resultTruncated, resultRows > 0, pages > 0 else { return }
    let snapshot = ResultExport(
      source: resultPage, names: cols, indexes: IndexSet(cols.indices), snapshot: [],
      typed: typedPage, allPages: pages, expected: resultRows, truncated: resultTruncated)
    copyResult(snapshot, as: kind, headers: headers, to: board)
  }

  var canCopyMarkdown: Bool {
    canUseGrid && !gridEditing.pending && !grid.selectedRowIndexes.isEmpty
      && (grid.selectedRowIndexes.last ?? -1) < display.count
      && workspace?.activeTool == nil && workspace?.current === self
  }

  var canCopyMarkdownReport: Bool {
    canCopyMarkdown && completedReport && !statusUnknown && !submissionRefused
      && reportSource?.job == job && reportSource?.sql == lastSQL && (0..<resultCount).contains(set)
  }

  func copyMarkdownTable(to board: NSPasteboard = .general) {
    if previewActive { copyFormattedPreview(.markdown, to: board) }
    else if canCopyMarkdown { copyFormattedResult(.markdown, scope: .selection, to: board) }
  }

  func copyMarkdownReport(to board: NSPasteboard = .general) {
    guard canCopyMarkdownReport, let source = reportSource, let snapshot = selectedExport(.selection),
      let ws = workspace, ws.owner?.active === ws, window?.attachedSheet == nil else { return }
    var report = MarkdownReport(report: queryReport, database: source.database, set: set)
    let target = MarkdownSelection(self)
    let change = board.changeCount
    let form = MarkdownReportDialog(report, rows: snapshot.expected, columns: snapshot.indexes.count)
    guard form.dialog.run() else { return }
    guard canCopyMarkdownReport, target == MarkdownSelection(self), ws.owner?.active === ws,
      window?.attachedSheet == nil, board.changeCount == change else {
      notice(L("report.changed"))
      return
    }
    report.includeSQL = form.sql.state == .on
    report.includeDatabase = form.database.state == .on
    report.includePlan = form.plan.state == .on
    copyResult(snapshot, as: .markdown, headers: true, to: board, report: report)
  }

  private func selectedExport(_ scope: GridTransfer.Scope) -> ResultExport? {
    guard canUseGrid,
      let (rows, indexes) = scope.resolve(
        display, selected: grid.selectedRowIndexes, columns: cols, rectangle: grid.cellColumns)
    else { return nil }
    return ResultExport(
      source: resultPage, names: cols, indexes: indexes, snapshot: rows,
      typed: typedPage, allPages: nil, expected: rows.count, truncated: false)
  }

  func copyFormattedResult(
    _ kind: ResultFormat, scope: GridTransfer.Scope, to board: NSPasteboard = .general
  ) {
    guard let snapshot = selectedExport(scope) else { return }
    copyResult(snapshot, as: kind, headers: true, to: board)
  }

  private func copyResult(
    _ snapshot: ResultExport, as kind: ResultFormat, headers: Bool, to board: NSPasteboard,
    report: MarkdownReport? = nil
  ) {
    let selection = MarkdownSelection(self)
    copySnapshot(snapshot, as: kind, headers: headers, to: board, report: report) { tab in
      tab.canUseGrid && tab.resultPage == snapshot.source && selection == MarkdownSelection(tab)
        && (report == nil || tab.canCopyMarkdownReport)
    }
  }

  func copyFormattedPreview(_ kind: ResultFormat, to board: NSPasteboard = .general) {
    guard canExportPreview, let page = tableSnapshot else { return }
    let table = preview.table
    let selected = table.selectedRowIndexes
    let columns = table.tableColumns
    let order = columns.compactMap { Int($0.identifier.rawValue) }
    guard !selected.isEmpty, !order.isEmpty, order.count == columns.count,
      order.allSatisfy(page.columns.indices.contains),
      selected.allSatisfy(preview.rows.indices.contains),
      selected.allSatisfy({ row in order.allSatisfy(preview.rows[row].indices.contains) })
    else { return }
    let request = requestNumber
    let rows = selected.map { preview.rows[$0] }
    let snapshot = ResultExport(
      source: page.source, names: page.columns, indexes: IndexSet(order), snapshot: rows,
      typed: page.typed, allPages: nil, expected: rows.count, truncated: false, columnOrder: order)
    copySnapshot(snapshot, as: kind, headers: true, to: board) { tab in
      tab.canExportPreview && tab.requestNumber == request && tab.tableSnapshot?.snapshotID == page.snapshotID
        && tab.preview.table.selectedRowIndexes == selected
        && tab.preview.table.tableColumns == columns
    }
  }

  private func copySnapshot(
    _ snapshot: ResultExport, as kind: ResultFormat, headers: Bool, to board: NSPasteboard,
    report: MarkdownReport? = nil, current: @escaping (QueryPane) -> Bool
  ) {
    cancelSelectionRead()
    let change = board.changeCount
    let titles = snapshot.outputColumns.map { snapshot.names[$0] }
    var options = ResultFile(kind, columns: titles, target: "", lite: profile.lite)
    options.header = headers
    options.crlf = false
    let format = options
    let progress = Progress(totalUnitCount: Int64(snapshot.expected))
    selectionRead = (progress, summary.stringValue)
    summary.stringValue = L("grid.copying")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result {
        guard let report else { return try snapshot.clipboardText(format, progress: progress) }
        return try report.text(snapshot, format: format, progress: progress)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, progress === self.selectionRead?.progress else { return }
        self.cancelSelectionRead()
        guard current(self),
          self.window?.attachedSheet == nil, self.workspace?.current === self, self.workspace?.activeTool == nil,
          self.workspace?.owner?.active === self.workspace, board.changeCount == change
        else { return }
        switch result {
        case .success(let text): Self.publishText(text, to: board)
        case .failure(is CancellationError): break
        case .failure(let error): notice(error.localizedDescription)
        }
      }
    }
  }
}
