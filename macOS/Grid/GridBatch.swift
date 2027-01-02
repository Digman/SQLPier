import AppKit

extension GridEditing {
  private func review(_ plan: (sql: String, expected: Int), kind: GridSave.Kind, source: GridSource,
    selection: IndexSet, field: Int)
  {
    guard ready, !pending, source.matches(tab), table.selectedRowIndexes == selection else { return }
    let panel = SQLReview(plan.sql, table: source.shape.table, expected: plan.expected,
      profile: tab.profile, database: source.shape.database)
    guard panel.run(), ready, !pending, source.matches(tab),
      table.selectedRowIndexes == selection else { return }
    let destination = Destination(row: selection.first ?? 0, column: field)
    GridSave(self, source: source, kind: kind, sql: plan.sql, expected: plan.expected,
      destination: destination).start()
  }

  func batchInput(_ field: Int, mode: RowMutation.Mode? = nil) {
    let selected = table.selectedRowIndexes
    guard ready, !pending, let source = GridSource(tab), source.fields.indices.contains(field),
      !source.keys.isEmpty, !source.keys.contains(field), selected.count > 1, RowBudget.changes.contains(selected.count),
      selected.allSatisfy(rows.indices.contains) else { return }
    let name = cellText(source.fields[field][0])
    let input: RowMutation.Input
    if let mode {
      input = .init(mode: mode)
    } else {
      let title = L("row.setColumn", ["name": name, "n": String(selected.count)])
      guard let value = inputValue(title, detail: source.shape.target,
        placeholder: cellText(source.fields[field][1]), action: L("ui.preview"), symbol: "rectangle.stack"),
        ready, !pending, source.matches(tab), table.selectedRowIndexes == selected else { return }
      input = .init(mode: .text, text: value)
    }
    resolve(selected.map { rows[$0] }, source: source, updating: [field]) { editor, values in
      var mutation = try RowMutation(action: .update, target: source.shape.target, lite: source.shape.lite,
        fields: source.fields, keys: source.keys, row: values.first, inlineLimit: source.inlineLimit,
        additionalRows: Array(values.dropFirst()))
      mutation.stage(input, at: field)
      editor.review(try mutation.plan(), kind: .update, source: source, selection: selected, field: field)
    }
  }

  func pasteBlock(insert: Bool, board: NSPasteboard = .general) {
    guard ready, browsing, !pending, let source = GridSource(tab) else { return }
    let selected = table.selectedRowIndexes
    let from = column
    let fields = displayedFields(source.fields.count)
    let titles = source.fields.map { cellText($0[0]) }
    do {
      let block = try GridTransfer.read(board, width: titles.count)
      guard let width = block.rows.first?.count, width > 0 else { throw PierError(L("row.rect")) }
      let start = fields.firstIndex(of: from)
      let span = start.map { Array(fields.dropFirst($0).prefix(width)) } ?? []
      if insert {
        let generated = IndexSet(source.fields.indices.filter {
          FieldRule(source.fields[$0], primary: source.keys.contains($0), lite: source.shape.lite)?.generated != false
        })
        let positions = width == fields.count ? fields : span
        let data = block.names.isEmpty && positions.count == width
          ? GridTransfer(names: positions.map { titles[$0] }, rows: block.rows) : block
        let statement = try data.insert(source.shape.target, columns: titles, selected: [],
          generated: generated, lite: source.shape.lite, inlineLimit: source.inlineLimit)
        review((statement, block.rows.count), kind: .insert, source: source, selection: selected, field: from)
        return
      }
      guard let first = selected.first, !source.keys.isEmpty, width == span.count,
        RowBudget.changes.contains(block.rows.count), selected.count == 1 || selected.count == block.rows.count
      else { throw PierError(L("gridPaste.shape")) }
      let target = selected.count == 1 ? IndexSet(integersIn: first..<(first + block.rows.count)) : selected
      guard target.allSatisfy(rows.indices.contains) else { throw PierError(L("gridPaste.shape")) }
      let writer = RowStatements(target: source.shape.target, names: titles, keys: source.keys,
        lite: source.shape.lite, types: source.fields.map { cellText($0[1]) })
      resolve(target.map { rows[$0] }, source: source, updating: IndexSet(span)) { editor, records in
        let plan = try writer.rectangle(block, positions: span, records: records,
          fields: source.fields, inlineLimit: source.inlineLimit)
        editor.review(plan, kind: .update, source: source, selection: selected, field: from)
      }
    } catch let issue as RowMutation.Issue {
      note(L(issue.key), problem: true)
    } catch { note(error.localizedDescription, problem: true) }
  }

  func addBlockMenu(_ menu: NSMenu, source: GridSource, field: Int, valid: Bool) {
    guard browsing, !pending else { return }
    let selected = table.selectedRowIndexes
    if valid, selected.count > 1, RowBudget.changes.contains(selected.count), !source.keys.isEmpty,
      source.fields.indices.contains(field), !source.keys.contains(field),
      FieldRule(source.fields[field], primary: false, lite: source.shape.lite)?.generated == false
    {
      let group = menu.group("gridEdit.set")
      group.supermenu?.items.first(where: { $0.submenu === group })?.title =
        L("row.setColumn", ["name": cellText(source.fields[field][0]), "n": String(selected.count)])
      group.entry("gridPaste.value", "pencil", ready) { [weak self] in self?.batchInput(field) }
      let options = RowMutation.quickModes(source.fields[field], primary: false, lite: source.shape.lite)
      for (mode, title) in [(RowMutation.Mode.null, "row.setNull"), (.text, "row.setEmpty"),
        (.emptyBytes, "row.setEmptyBytes"), (.databaseDefault, "row.resetDefault")] where options.contains(mode) {
        group.entry(title, "", ready) { [weak self] in self?.batchInput(field, mode: mode) }
      }
    }
    if valid && !source.keys.isEmpty {
      menu.entry("gridPaste.replace", "square.and.pencil", ready && RowBudget.changes.contains(selected.count)) {
        [weak self] in self?.pasteBlock(insert: false)
      }
    }
    menu.entry("ui.paste_tsv", "doc.on.clipboard", ready) { [weak self] in self?.pasteBlock(insert: true) }
  }
}
