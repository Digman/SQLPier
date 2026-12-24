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
    selected: Int, visible: Int, block: Bool, cell: Bool,
    perform: @escaping (GridCopy) -> Void
  ) -> NSMenu {
    if block {
      entry("ui.copy_selection", "doc.on.doc") { perform(.selection(false)) }
    } else if cell {
      entry("grid.copyCell", "doc.on.doc") { perform(.cell) }
    }
    let name = selected > 1 ? "grid.copyRows" : "grid.copyRow"
    entry(name, "rectangle.split.3x1", selected > 0) { perform(.rows(false)) }
    items.last?.title = L(name, ["n": String(selected)])
    let more = group("grid.moreCopy")
    if block {
      if cell { more.entry("grid.copyCell") { perform(.cell) } }
      more.entry("grid.copyBlockHeader") { perform(.selection(true)) }
    }
    more.entry("grid.copyRowsHeader", "", selected > 0) { perform(.rows(true)) }
    if visible > selected {
      more.entry("grid.copyVisible") { perform(.visible) }
      more.items.last?.title = L("grid.copyVisible", ["n": String(visible)])
    }
    more.divide()
    if cell { more.entry("grid.columnName") { perform(.name) } }
    more.entry("grid.columnNames") { perform(.names) }
    return more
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
    return SQL.sameName(workspace?.shape?.target, previewTarget)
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
    let group = menu.group("grid.all")
    let available = canUseGrid && !resultTruncated && resultRows > 0 && pages > 0
    if let item = menu.items.last {
      item.title =
        resultTruncated
        ? L("grid.clipped")
        : L("grid.all", ["n": resultRows.formatted()])
    }
    for (key, kind, headers) in [
      ("grid.allTSV", ResultFormat.tsv, false), ("grid.allHeaders", .tsv, true),
      ("grid.allCSV", .csv, true), ("grid.allJSON", .json, false),
    ] {
      group.entry(key, "", available) { [weak self] in
        self?.copyCachedResult(kind, headers: headers)
      }
    }
    if !available {
      group.entry("ui.export_results", "", canUseGrid) { [weak self] in self?.exportRows() }
    }
  }

  func copyCachedResult(_ kind: ResultFormat, headers: Bool, to board: NSPasteboard = .general) {
    guard canUseGrid, !resultTruncated, resultRows > 0, pages > 0 else { return }
    cancelSelectionRead()
    let source = resultPage
    let version = gridVersion
    let selection = grid.selectedRowIndexes
    let rectangle = grid.cellColumns
    let change = board.changeCount
    let snapshot = ResultExport(
      source: source, names: cols, indexes: IndexSet(cols.indices), snapshot: [],
      typed: typedPage, allPages: pages, expected: resultRows, truncated: resultTruncated)
    var options = ResultFile(kind, columns: cols, target: "", lite: profile.lite)
    options.header = headers
    options.crlf = false
    let format = options
    let progress = Progress(totalUnitCount: Int64(resultRows))
    selectionRead = (progress, summary.stringValue)
    summary.stringValue = L("grid.copying")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try snapshot.clipboardText(format, progress: progress) }
      DispatchQueue.main.async { [weak self] in
        guard let self, progress === self.selectionRead?.progress else { return }
        self.cancelSelectionRead()
        guard self.canUseGrid, self.resultPage == source, self.gridVersion == version,
          self.grid.selectedRowIndexes == selection, self.grid.cellColumns == rectangle,
          self.window?.attachedSheet == nil, self.workspace?.current === self,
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
