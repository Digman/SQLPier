import AppKit

/// Standard TSV for other apps plus a typed representation for SQLPier.
/// Unknown external strings such as "base64:…" always remain plain text.
struct GridTransfer: Codable {
  let names: [String]
  let rows: [[FieldValue]]
  static let type = NSPasteboard.PasteboardType("app.sqlpier.grid.v1")

  enum Scope {
    case selection, rows, visible

    /// A whole-row copy ignores the highlighted column range. The ordered
    /// index set indexes the displayed page, after local sorting/filtering.
    func resolve(_ page: Cells, selected: IndexSet, columns: [String], rectangle: IndexSet) -> (
      Cells, IndexSet
    )? {
      guard !page.isEmpty, !columns.isEmpty, self == .visible || !selected.isEmpty,
        selected.allSatisfy(page.indices.contains)
      else { return nil }
      let source = self == .visible ? page : selected.map { page[$0] }
      let indexes =
        self == .selection && !rectangle.isEmpty
        ? rectangle : IndexSet(columns.indices)
      guard indexes.allSatisfy(columns.indices.contains),
        source.allSatisfy({ $0.count == columns.count })
      else { return nil }
      return (source, indexes)
    }
  }
  static func tsvField(_ value: FieldValue) -> String {
    if value == .null { return "\\N" }
    let s = value.raw
    if s.isEmpty || s == "\\N" || s.utf8.contains(where: { [9, 10, 13, 34].contains($0) }) {
      return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }
    return s
  }
  func tsv(headers: Bool) -> String {
    let records = headers ? [names.map(FieldValue.text)] + rows : rows
    return records.map { $0.map(Self.tsvField).joined(separator: "\t") }.joined(separator: "\n")
  }

  func write(to board: NSPasteboard, headers: Bool, typed: Bool) throws {
    let item = NSPasteboardItem()
    guard item.setString(tsv(headers: headers), forType: .string) else {
      throw PierError(L("row.copyError"))
    }
    if typed {
      guard item.setData(try JSONEncoder().encode(self), forType: Self.type) else {
        throw PierError(L("row.copyError"))
      }
    }
    board.clearContents()
    guard board.writeObjects([item]) else { throw PierError(L("row.copyError")) }
  }
  static func read(_ board: NSPasteboard, width: Int) throws -> Self {
    if let data = board.data(forType: type) {
      guard data.count <= 16 << 20, let block = try? JSONDecoder().decode(Self.self, from: data),
        !block.names.isEmpty, block.names.count <= width, RowBudget.inserts.contains(block.rows.count),
        block.rows.allSatisfy({ $0.count == block.names.count })
      else {
        throw PierError(L("ui.paste_at_most_1_000_rows"))
      }
      return block
    }
    // 剪贴板没有文件签名。AppKit 的 string(forType:) 会丢失首字段的 U+FEFF。
    guard let data = board.data(forType: .string), data.count <= RowBudget.bytes,
      let tsv = String(exactBytes: data) else {
      throw PierError(L("ui.paste_at_most_1_000_rows"))
    }
    let plain = try SQL.csv(tsv, delimiter: 9, rowLimit: RowBudget.inserts.upperBound, columnLimit: width, stripBOM: false)
    guard let first = plain.first, plain.allSatisfy({ $0.count == first.count }) else {
      throw PierError(L("ui.paste_at_most_1_000_rows"))
    }
    return GridTransfer(names: [], rows: plain.map { $0.map { $0.map(FieldValue.text) ?? .null } })
  }

  /// A full-width block maps by position. For a partial block, use the exact
  /// selected rectangle or explicit, unambiguous column names from a typed copy.
  func insert(
    _ target: String, columns: [String], selected: IndexSet, generated: IndexSet, lite: Bool,
    inlineLimit: Int = .max
  ) throws -> String {
    guard let width = rows.first?.count, width > 0, RowBudget.inserts.contains(rows.count),
      rows.allSatisfy({ $0.count == width })
    else { throw PierError(L("ui.paste_at_most_1_000_rows")) }
    let positions: [Int]
    var named = [Int]()
    if !names.isEmpty {
      let lookup = Dictionary(grouping: columns.indices) { Data(columns[$0].utf8) }
      named = names.compactMap { name in
        guard let matches = lookup[Data(name.utf8)], matches.count == 1 else { return nil }
        return matches[0]
      }
    }
    let matched = named.count == width && Set(named).count == width
    if width == columns.count {
      guard generated.isEmpty || matched else { throw PierError(L("row.generatedSelection")) }
      positions = matched ? named : Array(columns.indices)
    } else if width == selected.count {
      positions = Array(selected)
    } else if matched {
      positions = named
    } else if width == columns.count - generated.count {
      positions = columns.indices.filter { !generated.contains($0) }
    } else {
      throw PierError(L("row.rect"))
    }
    guard positions.allSatisfy(columns.indices.contains) else { throw PierError(L("row.rect")) }
    let included = positions.indices.filter { !generated.contains(positions[$0]) }
    guard !included.isEmpty else { throw PierError(L("row.noWrite")) }
    // A complete row copy can contain generated values. Never silently drop
    // part of an explicitly selected block or a partial named transfer.
    guard width == columns.count || included.count == width else {
      throw PierError(L("row.generatedSelection"))
    }
    let list = included.map { SQL.ident(columns[positions[$0]]) }.joined(separator: ", ")
    var sql = "INSERT INTO \(target) (\(list)) VALUES\n"
    for (r, record) in rows.enumerated() {
      if r > 0 { sql += ",\n" }
      sql += "("
      var pageBytes = 0
      for (offset, c) in included.enumerated() {
        if offset > 0 { sql += ", " }
        let value = record[c]
        if case .encodedText = value, !lite { throw PierError(L("row.encoded")) }
        pageBytes += value.pageBytes(lite: lite, inlineLimit: inlineLimit)
        guard pageBytes <= FieldCodec.rowLimit else { throw PierError(L("row.pageLimit")) }
        guard value.byteCount <= FieldCodec.fileLimit,
          sql.utf8.count + value.literalSize(lite: lite) < RowBudget.bytes - 1
        else { throw PierError(L("field.sqlLimit")) }
        sql += value.literal(lite: lite)
      }
      sql += ")"
    }
    return sql + ";"
  }
}

extension QueryPane {
  var generatedColumns: IndexSet { IndexSet(cols.indices.filter { rule($0)?.generated == true }) }
  func transfer(_ selected: Cells, indexes: IndexSet) -> GridTransfer? {
    guard !selected.isEmpty, !indexes.isEmpty, indexes.allSatisfy(cols.indices.contains),
      selected.allSatisfy({ row in
        row.count == cols.count && !indexes.contains { row[$0] is DeferredCell }
      })
    else { return nil }
    return GridTransfer(
      names: indexes.map { cols[$0] },
      rows: selected.map { row in
        indexes.map { FieldValue(row[$0]) }
      })
  }
  func copyBlock(
    headers: Bool, scope: GridTransfer.Scope = .selection, to board: NSPasteboard = .general
  ) {
    guard canUseGrid else { return }
    guard
      let (source, indexes) = scope.resolve(
        display, selected: grid.selectedRowIndexes,
        columns: cols, rectangle: grid.cellColumns)
    else { return }
    withValues(source, columns: indexes, board: board) {
      pane, rows in
      guard let data = pane.transfer(rows, indexes: indexes) else { return }
      do { try data.write(to: board, headers: headers, typed: pane.typedPage) } catch {
        notice(error.localizedDescription)
      }
    }
  }

  func cancelSelectionRead() {
    guard let current = selectionRead else { return }
    selectionRead = nil
    current.progress.cancel()
    if [L("large.read"), L("grid.copying")].contains(summary.stringValue) {
      summary.stringValue = current.previous
    }
  }

  /// Keep a delayed copy or editor bound to its initiating selection. A
  /// newer clipboard owner, sort, tab change or different result wins.
  func withValues(
    _ chosen: Cells, columns: IndexSet, board: NSPasteboard? = nil,
    use: @escaping (QueryPane, Cells) -> Void
  ) {
    cancelSelectionRead()
    guard chosen.allSatisfy({ row in columns.allSatisfy(row.indices.contains) }) else { return }
    guard chosen.contains(where: { row in columns.contains { row[$0] is DeferredCell } }) else {
      use(self, chosen)
      return
    }
    let snapshot = mode == "classic.table_data" ? tableSnapshot : nil
    // 同页刷新期间仍可复制屏幕上的快照；翻页和编辑不借用在途页面。
    if mode == "classic.table_data" {
      guard previewActive, !previewPaging, board != nil || !previewLoading, snapshot?.cache != nil else { return }
    }
    let source = snapshot?.source ?? resultPage
    let snapshotID = snapshot?.snapshotID
    let request = Progress(totalUnitCount: -1)
    let selected = MarkdownSelection(self)
    let count = board?.changeCount
    selectionRead = (request, summary.stringValue)
    summary.stringValue = L("large.read")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result {
        var budget = 16 << 20
        return try source.resolve(
          chosen, columns: columns, remaining: &budget, overflow: L("large.copyLimit"),
          progress: request)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, request === self.selectionRead?.progress else { return }
        self.cancelSelectionRead()
        guard selected == MarkdownSelection(self), !self.closedSession,
          self.workspace?.current === self, self.workspace?.activeTool == nil, self.workspace?.owner?.active === self.workspace,
          board?.changeCount == count, self.window?.attachedSheet == nil
        else { return }
        if let snapshotID {
          guard self.previewActive, !self.previewPaging, board != nil || !self.previewLoading,
            self.tableSnapshot?.snapshotID == snapshotID else { return }
        } else if !self.canUseGrid || self.resultPage != source { return }
        do { use(self, try result.get()) } catch { notice(error.localizedDescription) }
      }
    }
  }
  func insertClipboard(_ board: NSPasteboard = .general) throws -> (String, Int) {
    guard baseTableMetadata else { throw PierError(L("row.stale")) }
    let data = try GridTransfer.read(board, width: cols.count)
    let sql = try data.insert(
      target, columns: cols, selected: grid.cellColumns, generated: generatedColumns,
      lite: profile.lite, inlineLimit: inlineLimit)
    return (sql, data.rows.count)
  }
}
