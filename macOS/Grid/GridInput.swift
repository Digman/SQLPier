import AppKit

class EditableTable: NSTableView {
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    guard hit != nil, hit !== self, isEnabled else { return hit }
    // AppKit's alternating-row background may otherwise swallow clicks after a resize.
    return belowLastRow(convert(point, from: superview)) ? self : hit
  }
}

extension NSTableView {
  func belowLastRow(_ point: NSPoint) -> Bool {
    let end = numberOfRows == 0 ? 0 : rect(ofRow: numberOfRows - 1).maxY
    return visibleRect.contains(point) && point.y >= end
  }
}

extension GridEditing {
  func isTable(_ view: NSTableView) -> Bool {
    visible && table === view
  }

  /// Only a plain click below the data leaves the current row. A missing row
  /// from a context menu, keyboard navigation or a header is not a save request.
  func handleMouseDown(_ event: NSEvent, in view: NSTableView, row: Int, column: Int) -> Bool {
    guard event.type == .leftMouseDown, isTable(view),
      event.modifierFlags.intersection([.control, .command, .shift]).isEmpty
    else { return false }
    if row == -1 {
      let point = view.convert(event.locationInWindow, from: nil)
      guard view.belowLastRow(point), !event.modifierFlags.contains(.option)
      else { return false }
      if event.clickCount == 2 {
        if !pending && ready { insert(prefer: column) }
        return true
      }
      guard event.clickCount == 1, pending else { return false }
      if ready {
        finishEditor()
        if let draft { _ = leaveRow(draft, to: nil) }
      }
      return true
    }
    guard event.clickCount == 2, (0..<view.numberOfRows).contains(row), view.tableColumns.indices.contains(column)
    else { return false }
    if let operation {
      operation.continueEditing(row: row, column: column)
      return true
    }
    guard move(to: row, column: column, edit: true) else { return true }
    tab.window?.makeFirstResponder(view)
    view.selectRowIndexes([row], byExtendingSelection: false)
    if let grid = view as? CellGrid { grid.anchor = (row, column) }
    setColumn(column)
    begin(row, column)
    return true
  }

  func rowCount(in view: NSTableView, data: Int) -> Int {
    guard isTable(view), let draft, draft.row == data, draft.model.action != .update else {
      return data
    }
    return data + 1
  }

  func cell(_ view: NSTableView, row: Int, column: Int) -> GridField? {
    guard isTable(view), let draft, draft.row == row, draft.model.columns.indices.contains(column)
    else { return nil }
    let cell = GridField(labelWithString: "")
    cell.font = TextRole.result.font
    cell.textColor = Design.muted
    let model = draft.model
    let changed = model.inputs[column] != model.initial[column]
    if let value = model.displayValue(at: column) {
      cell.show(value.gridValue)
    } else {
      cell.stringValue = L(model.columns[column].rule.generated ? "row.generated" : "row.default")
    }
    if changed {
      cell.textColor = Design.positive
      cell.font = TextRole.result.style.emphasis
    }
    return cell
  }

  private func drawRow(_ index: Int) {
    guard table.numberOfRows > index, index >= 0 else { return }
    table.reloadData(
      forRowIndexes: [index], columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
    tab.marks.needsDisplay = true
  }

  func clearDraft() {
    guard let old = draft else { return }
    draft = nil
    if old.model.action != .update {
      table.removeRows(at: [old.row], withAnimation: [])
      tab.marks.needsDisplay = true
    }
  }

  func discard() {
    guard !saving else { return }
    let old = draft?.row
    finishEditor(cancel: true)
    clearDraft()
    needsManualSave = false
    if let old { drawRow(old) }
    note()
    tab.window?.makeFirstResponder(table)
    if browsing && !tab.previewActive { tab.reconcilePreview() }
  }

  /// If the user picks another record, save before allowing the selection
  /// to move. On failure, leave the original row under the cursor.
  func move(to row: Int, column: Int, edit: Bool = false) -> Bool {
    guard visible else { return true }
    if saving || uncertain { return false }
    finishEditor()
    guard let draft, draft.row != row else { return true }
    guard row >= 0 else { return false }
    return leaveRow(draft, to: .init(row: row, column: max(0, column), edit: edit))
  }

  private func leaveRow(_ draft: Draft, to destination: Destination?) -> Bool {
    guard !needsManualSave else {
      if !error { note(L("gridEdit.manual"), problem: true) }
      return false
    }
    if draft.model.action == .insert && !draft.model.dirty {
      discard()
      return true
    }
    commit(to: destination)
    return false
  }

  func begin(_ row: Int, _ column: Int, typing: NSEvent? = nil, sheet: Bool = false) {
    guard ready, visible, row >= 0, table.tableColumns.indices.contains(column),
      move(to: row, column: column, edit: true)
    else { return }
    guard let source = GridSource(tab) else {
      if (browsing && waitingFields) || (!browsing && tab.fetchingFields) {
        requestedCell = .init(row: row, column: column, edit: true)
        note(L("row.checkFields"))
      } else if rows.indices.contains(row) {
        tab.inspect(row: row, column: visualColumn(column))
      }
      return
    }
    guard source.fields.indices.contains(column) else { return }
    guard rows.indices.contains(row) || draft?.row == row else { return }
    if source.keys.isEmpty && draft == nil {
      if typing == nil { tab.inspect(row: row, column: visualColumn(column)) }
      note(L("gridEdit.noKey"))
      return
    }
    table.selectRowIndexes([row], byExtendingSelection: false)
    setColumn(column)
    if draft != nil {
      startInput(column, typing: typing, sheet: sheet)
      return
    }
    let values = rows[row]
    resolve([values], source: source) { editor, data in
      guard let record = data.first, editor.table.selectedRow == row else { return }
      let model = try source.mutation(.update, row: record)
      editor.draft = Draft(source: source, row: row, model: model)
      editor.startInput(column, typing: typing, sheet: sheet)
    }
  }

  func insert(copy: Bool = false, prefer: Int? = nil) {
    guard ready, let source = GridSource(tab), canLeave() else { return }
    let selected = table.selectedRow
    if copy && (!rows.indices.contains(selected) || table.numberOfSelectedRows != 1) { return }
    resolve(copy ? [rows[selected]] : [], source: source) { editor, data in
      let model = try source.mutation(copy ? .duplicate : .insert, row: data.first)
      let available = editor.displayedFields(model.columns.count).filter { !model.columns[$0].rule.generated }
      guard
        let column = prefer.flatMap({
          available.contains($0) && !model.columns[$0].automatic ? $0 : nil
        })
          ?? available.first(where: { !model.columns[$0].primary && !model.columns[$0].automatic })
          ?? available.first
      else { throw RowMutation.Issue("row.noWrite") }
      let row = editor.rows.count
      editor.draft = Draft(source: source, row: row, model: model)
      editor.table.insertRows(at: [row], withAnimation: [])
      editor.tab.marks.needsDisplay = true
      editor.table.selectRowIndexes([row], byExtendingSelection: false)
      editor.setColumn(column)
      editor.startInput(column, typing: nil)
    }
  }

  func resolve(
    _ values: Cells, source: GridSource, action: @escaping (GridEditing, Cells) throws -> Void
  ) {
    let accept: (QueryPane, Cells) -> Void = { [weak self] tab, records in
      guard let self, self.ready, self.draft == nil, source.matches(tab) else { return }
      do { try action(self, records) } catch let issue as RowMutation.Issue {
        self.note(L(issue.key), problem: true)
      } catch { self.note(error.localizedDescription, problem: true) }
    }
    if values.containsDeferred {
      tab.withValues(values, columns: IndexSet(source.fields.indices), use: accept)
    } else {
      accept(tab, values)
    }
  }

  private func startInput(_ i: Int, typing: NSEvent?, sheet: Bool = false) {
    guard let draft, draft.source.matches(tab), draft.model.columns.indices.contains(i) else {
      note(L("row.stale"), problem: true)
      return
    }
    let c = draft.model.columns[i]
    if c.rule.generated {
      endEmptyDraft()
      note(L("row.generatedHint"))
      return
    }
    editingColumn = i
    table.scrollRowToVisible(draft.row)
    table.scrollColumnToVisible(visualColumn(i))
    if sheet || draft.model.needsSheet(i) {
      editLarge(draft, i)
      return
    }
    let input = InlineTextField()
    input.isEditable = true
    input.isSelectable = true
    input.lineBreakMode = .byClipping
    input.cell?.isScrollable = true
    input.font = TextRole.result.font
    if case .number? = c.original { input.alignment = .right }
    input.setAccessibilityLabel(c.name)
    let value = draft.model.displayValue(at: i)
    originalInput = value == .null ? "" : value?.raw ?? ""
    input.stringValue = originalInput
    if value == nil || value == .null {
      input.placeholderString = value == .null ? "NULL" : L("row.default")
    }
    input.delegate = self
    let box = FieldChoices.parse(c.type).map { ChoiceInput(input, choices: $0) as InlineFieldCell }
      ?? InlineFieldCell(input)
    editor = input
    editorChanged = false
    table.addSubview(box, positioned: .above, relativeTo: nil)
    positionEditor()
    guard input.window?.makeFirstResponder(input) == true,
      let field = input.currentEditor() as? NSTextView
    else {
      finishEditor(cancel: true)
      note(L("gridEdit.focus"), problem: true)
      return
    }
    field.selectAll(nil)
    note()
    if let typing { field.interpretKeyEvents([typing]) }
  }

  func positionEditor() {
    guard let editor, let draft, let box = editor.superview, table === box.superview,
      table.numberOfRows > draft.row, table.tableColumns.indices.contains(editingColumn)
    else { return }
    let rect = table.frameOfCell(atColumn: visualColumn(editingColumn), row: draft.row)
    if box.frame != rect { box.frame = rect }
    box.layoutSubtreeIfNeeded()
  }

  private func editLarge(_ draft: Draft, _ index: Int) {
    guard let parent = tab.window, let owner = tab.workspace?.owner, parent.attachedSheet == nil,
      tab.fieldSheet == nil else {
      endEmptyDraft()
      return
    }
    let selection = FieldSelection(draft: draft, index: index, tab: tab)
    let viewer = FieldSheet(tab, selection: selection) { [weak self] value in
      guard let self, let current = self.draft, current.id == draft.id, self.ready,
        current.model.inputs.indices.contains(index), current.model.inputs[index] == draft.model.inputs[index],
        self.editor == nil || self.editingColumn != index, draft.source.matches(self.tab)
      else { return false }
      let input: RowMutation.Input
      switch value {
      case .null: input = .init(mode: .null)
      case .binary(let data), .encodedText(let data):
        input = .init(mode: .hex, text: FieldCodec.hex(data))
      case .text, .number: input = .init(mode: .text, text: value.raw)
      }
      self.draft?.model.stage(input, at: index)
      self.drawRow(draft.row)
      self.note()
      return true
    }
    tab.fieldSheet = viewer
    viewer.panel.present(in: owner, for: tab, retaining: viewer, cancel: { [weak viewer] in
      viewer?.cancel()
    }) { [weak self] _ in
      guard let self else { return }
      self.tab.fieldSheet = nil
      guard self.draft?.id == draft.id else { return }
      self.endEmptyDraft()
      if self.tab.workspace?.current === self.tab { self.tab.window?.makeFirstResponder(self.table) }
    }
    viewer.panel.makeFirstResponder(viewer.text)
  }

  func endEmptyDraft() {
    if let draft, draft.model.action == .update && !draft.model.dirty && editor == nil {
      self.draft = nil
      needsManualSave = false
    }
    update()
  }

  func finishEditor(cancel: Bool = false) {
    guard let input = editor, let draft else { return }
    let text = input.currentEditor()?.string ?? input.stringValue
    let modified = editorChanged || !text.utf8.elementsEqual(originalInput.utf8)
    input.delegate = nil
    editor = nil
    editorChanged = false
    input.abortEditing()
    (input.superview as? ChoiceInput)?.dismissDate()
    input.superview?.removeFromSuperview()
    if !cancel && modified {
      self.draft?.model.stage(.init(mode: .text, text: text), at: editingColumn)
      message = ""
      error = false
    }
    endEmptyDraft()
    drawRow(draft.row)
  }

  func controlTextDidChange(_ obj: Notification) {
    guard let input = obj.object as? NSTextField, input === editor else { return }
    editorChanged = true
    note()
  }

  func controlTextDidEndEditing(_ obj: Notification) {
    guard let input = obj.object as? NSTextField, input === editor,
      (input.superview as? ChoiceInput)?.choosing != true else { return }
    finishEditor()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard control === editor, !textView.hasMarkedText(), let draft else { return false }
    let row = draft.row
    let current = editingColumn
    var next = current
    var target = row
    switch selector {
    case #selector(NSResponder.cancelOperation(_:)):
      finishEditor(cancel: true)
      if draft.model.action == .insert && !draft.model.dirty { discard() }
      tab.window?.makeFirstResponder(table)
      return true
    case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
      let direction = selector == #selector(NSResponder.insertTab(_:)) ? 1 : -1
      let columns = draft.model.columns
      let fields = displayedFields(columns.count).filter { !columns[$0].rule.generated }
      guard let index = fields.firstIndex(of: current) else { return false }
      if fields.indices.contains(index + direction) {
        next = fields[index + direction]
      } else {
        target += direction
        next = fields[direction == 1 ? 0 : fields.count - 1]
      }
    case #selector(NSResponder.insertNewline(_:)):
      let fields = displayedFields(draft.model.columns.count)
      if let index = fields.firstIndex(of: current), index + 1 < fields.count {
        next = fields[index + 1]
      }
    case #selector(NSResponder.moveUp(_:)): target -= 1
    case #selector(NSResponder.moveDown(_:)): target += 1
    default: return false
    }
    let editNext =
      selector == #selector(NSResponder.insertTab(_:))
      || selector == #selector(NSResponder.insertBacktab(_:))
    finishEditor()
    tab.window?.makeFirstResponder(table)
    guard target >= 0, target < table.numberOfRows,
      move(to: target, column: next, edit: editNext)
    else { return true }
    if editNext {
      begin(target, next)
    } else {
      table.selectRowIndexes([target], byExtendingSelection: false)
      setColumn(next)
      table.scrollColumnToVisible(visualColumn(next))
      table.scrollRowToVisible(target)
    }
    return true
  }

  func key(_ event: NSEvent) -> Bool {
    guard visible else { return false }
    let chord = Chord(event)
    if Shortcuts.shared.matches("ui.save_sql_2", chord), hasEdits || saving {
      commit()
      return true
    }
    if chord == Chord("\u{1b}", []), pending {
      discard()
      return true
    }
    let row = table.selectedRow
    guard row >= 0 else { return false }
    if chord == .function(2) || chord == Chord("\r", []) {
      begin(row, column)
      return true
    }
    if event.keyCode == 125 || event.keyCode == 126 {
      let to = row + (event.keyCode == 125 ? 1 : -1)
      if !move(to: to, column: column) { return true }
    }
    guard event.modifierFlags.intersection([.control, .command, .option, .function]).isEmpty,
      event.characters?.unicodeScalars.first.map({ $0.value >= 32 && $0.value != 127 }) == true,
      table.numberOfSelectedRows == 1, GridSource(tab) != nil
    else { return false }
    begin(row, column, typing: event)
    return true
  }

  func selectAll(in view: NSTableView) -> Bool {
    guard isTable(view) else { return false }
    if canLeave() { view.selectRowIndexes(IndexSet(rows.indices), byExtendingSelection: false) }
    return true
  }

  /// AppKit range extensions can bypass the normal row click.
  func selection(in view: NSTableView, proposed: IndexSet) -> IndexSet {
    guard isTable(view) else { return proposed }
    if saving { return view.selectedRowIndexes }
    if let draft { return IndexSet(integer: draft.row) }
    return proposed.count > 1 ? proposed.intersection(IndexSet(rows.indices)) : proposed
  }
}
