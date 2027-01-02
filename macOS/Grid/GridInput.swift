import AppKit

class EditableTable: NSTableView {
  #if SQLPIER_UI_TESTS
    private(set) var fullReloads = 0
    override func reloadData() {
      fullReloads += 1
      super.reloadData()
    }
  #endif
  // nil exposes every column to AppKit. Only result grids opt into a buffer.
  private var displayedColumns: Set<NSTableColumn>?
  private var voiceOver: NSKeyValueObservation?
  var showsAllColumns = false {
    didSet { if oldValue != showsAllColumns { needsLayout = true } }
  }

  func configureResultGrid() {
    style = .plain
    rowSizeStyle = .custom
    usesAutomaticRowHeights = false
    intercellSpacing = NSSize(width: 1, height: 1)
    displayedColumns = []
    showsAllColumns = NSWorkspace.shared.isVoiceOverEnabled
    voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
      DispatchQueue.main.async { self?.showsAllColumns = NSWorkspace.shared.isVoiceOverEnabled }
    }
  }

  func displays(_ column: NSTableColumn) -> Bool {
    displayedColumns?.contains(column) ?? true
  }

  // Keep only mounted views and row geometry during readback. Toggling
  // NSTableView.isEnabled repaints the entire viewport on shared layers.
  private(set) var waitingRows: Int?
  var acceptsGridInput: Bool { isEnabled && waitingRows == nil }

  override func isAccessibilityEnabled() -> Bool {
    waitingRows == nil && super.isAccessibilityEnabled()
  }

  func waitForRows() { waitingRows = numberOfRows }
  func endRowWait() { waitingRows = nil }

  // Reuse rows by visible position. Their values can shift after a sort, filter or trigger.
  func resizeRows(from previous: Int, to count: Int) {
    if previous < count {
      insertRows(at: IndexSet(integersIn: previous..<count), withAnimation: [])
    } else if count < previous {
      removeRows(at: IndexSet(integersIn: count..<previous), withAnimation: [])
    }
  }

  // Compare what is actually on screen, including staged values. A trigger,
  // conversion or new order can change more than the submitted field.
  func refreshCells(_ rows: Cells, numeric: IndexSet = []) {
    let columns = tableColumns.enumerated().compactMap { index, column -> (Int, Int)? in
      guard displays(column), let field = Int(column.identifier.rawValue) else { return nil }
      return (index, field)
    }
    var missing = [(Int, IndexSet)]()
    enumerateAvailableRowViews { _, row in
      guard rows.indices.contains(row) else { return }
      var gaps = IndexSet()
      for (column, field) in columns {
        if let cell = self.view(atColumn: column, row: row, makeIfNecessary: false) as? GridField,
          rows[row].indices.contains(field) {
          cell.show(rows[row][field], numeric: numeric.contains(field), ifChanged: true)
        } else {
          gaps.insert(column)
        }
      }
      if !gaps.isEmpty { missing.append((row, gaps)) }
    }
    // A scroll during the read may expose slots for which the old model
    // could no longer supply a cell. Populate those from the new page.
    for (row, columns) in missing { reloadData(forRowIndexes: [row], columnIndexes: columns) }
  }

  // AppKit virtualizes rows, but requests a cell for every column in each
  // row. Track column objects so a reorder cannot reuse the wrong field.
  override func layout() {
    super.layout()
    let viewport = visibleRect
    guard voiceOver != nil, !viewport.isEmpty else { return }
    let columns = tableColumns
    let current: Set<NSTableColumn>?
    if showsAllColumns {
      guard displayedColumns != nil else { return }
      current = nil
    } else {
      let visible = columnIndexes(in: viewport)
      if let previous = displayedColumns, visible.allSatisfy({ previous.contains(columns[$0]) }) { return }
      // Materialize only visible columns. Keep recently visible neighbours
      // for short back-and-forth scrolls without preloading unseen fields.
      var needed = Set(visible.map { columns[$0] })
      if let previous = displayedColumns, !previous.isEmpty {
        let nearby = viewport.insetBy(dx: -0.75 * viewport.width, dy: 0).intersection(bounds)
        for index in columnIndexes(in: nearby) where previous.contains(columns[index]) {
          needed.insert(columns[index])
        }
      }
      current = needed
    }
    let changed = (current ?? Set(columns)).symmetricDifference(displayedColumns ?? Set(columns))
    displayedColumns = current
    guard !changed.isEmpty else { return }
    let indices = IndexSet(columns.indices.filter { changed.contains(columns[$0]) })
    var rows = IndexSet()
    enumerateAvailableRowViews { _, index in
      if (0..<self.numberOfRows).contains(index) { rows.insert(index) }
    }
    if !rows.isEmpty && !indices.isEmpty {
      reloadData(forRowIndexes: rows, columnIndexes: indices)
    }
  }

  // AppKit creates and sorts a separator view for every column. Keep the
  // native horizontal separator and paint vertical rules in each dirty strip.
  var drawsColumnRules = false {
    didSet {
      guard oldValue != drawsColumnRules else { return }
      needsDisplay = true
      enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
    }
  }

  func drawColumnRules(in rect: NSRect) {
    guard drawsColumnRules else { return }
    gridColor.setFill()
    for index in columnsAcross(rect) {
      let column = self.rect(ofColumn: index)
      if !column.isEmpty {
        NSRect(x: column.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
      }
    }
  }

  override func drawGrid(inClipRect clipRect: NSRect) {
    super.drawGrid(inClipRect: clipRect)
    drawColumnRules(in: clipRect)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    guard hit != nil, hit !== self, acceptsGridInput else { return hit }
    // AppKit's alternating-row background may otherwise swallow clicks after a resize.
    return belowLastRow(convert(point, from: superview)) ? self : hit
  }
}

extension NSTableView {
  func columnsAcross(_ rect: NSRect) -> IndexSet {
    columnIndexes(in: NSRect(x: rect.minX, y: visibleRect.minY, width: rect.width, height: 1))
  }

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
    if let count = (view as? EditableTable)?.waitingRows { return count }
    guard isTable(view), let draft, draft.row == data, draft.model.action != .update else {
      return data
    }
    return data + 1
  }

  func cell(_ view: NSTableView, row: Int, column: Int, reuse: GridField? = nil) -> GridField? {
    guard isTable(view), let draft, draft.row == row, draft.model.columns.indices.contains(column)
    else { return nil }
    let model = draft.model
    let changed = model.inputs[column] != model.initial[column]
    if model.action == .update, draft.replacements[column] == nil,
      !changed || model.columns[column].original == nil { return nil }
    let cell = reuse ?? GridField.reuse(in: view, owner: self)
    if let replacement = draft.replacements[column] {
      cell.show(replacement.title)
      cell.textColor = Design.positive
      return cell
    }
    if let value = model.displayValue(at: column) {
      cell.show(value.gridValue, numeric: browsing && tab.preview.numericColumns.contains(column))
    } else {
      cell.show(L(model.columns[column].rule.generated ? "row.generated" : "row.default"))
      cell.textColor = Design.muted
    }
    if changed {
      cell.textColor = Design.positive
      cell.font = TextRole.result.style.emphasis
    }
    return cell
  }

  func reloadCell(_ row: Int, field: Int) {
    let column = visualColumn(field)
    guard (0..<table.numberOfRows).contains(row), (0..<table.numberOfColumns).contains(column) else { return }
    if let view = table.view(atColumn: column, row: row, makeIfNecessary: false) as? GridField {
      if cell(table, row: row, column: field, reuse: view) != nil { return }
      if rows.indices.contains(row), rows[row].indices.contains(field) {
        view.show(rows[row][field], numeric: browsing && tab.preview.numericColumns.contains(field))
        return
      }
    }
    table.reloadData(forRowIndexes: [row], columnIndexes: [column])
  }

  func finishDraftRow(_ old: Draft?) {
    guard let old, old.model.action != .update else { return }
    if table.waitingRows == nil && table.numberOfRows > old.row {
      table.removeRows(at: [old.row], withAnimation: [])
    }
    // Even if the mounted row stays, its "+" marker becomes a row number.
    tab.marks.needsDisplay = true
  }

  func discard() {
    guard !saving else { return }
    let old = draft
    finishEditor(cancel: true)
    draft = nil
    finishDraftRow(old)
    needsManualSave = false
    if let old, old.model.action == .update {
      for index in old.model.inputs.indices
      where old.model.inputs[index] != old.model.initial[index] || old.replacements[index] != nil {
        reloadCell(old.row, field: index)
      }
    }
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
    if draft.model.action == .insert && !draft.dirty {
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
      if checkingFields {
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
    if rows.indices.contains(row), let ref = rows[row][column] as? DeferredCell,
      (ref.bytes > FieldCodec.pageThreshold && !(sheet && ref.kind == .text && ref.bytes < FieldCodec.fileLimit))
        || source.keys.contains(where: { rows[row][$0] is DeferredCell })
        || FieldRule(source.fields[column], primary: source.keys.contains(column), lite: source.shape.lite)?.generated == true {
      tab.inspect(row: row, column: visualColumn(column))
      return
    }
    withDraft(row, column, source: source) { editor in
      editor.startInput(column, typing: typing, sheet: sheet)
    }
  }

  private func replacementTarget(_ row: Int, _ column: Int) -> (source: GridSource, rule: FieldRule)? {
    guard browsing, tab.profile.num("tableFields") == 1, !saving, !tab.previewLoading,
      let source = GridSource(tab), !source.keys.isEmpty, !source.keys.contains(column),
      rows.indices.contains(row), source.fields.indices.contains(column),
      source.keys.allSatisfy({ !(rows[row][$0] is NSNull) && !(rows[row][$0] is DeferredCell) }),
      draft == nil || draft?.row == row,
      let rule = FieldRule(source.fields[column], primary: false, lite: source.shape.lite),
      !rule.generated, rule.type == .text || rule.type == .binary
    else { return nil }
    return (source, rule)
  }

  func canReplaceFile(_ row: Int, _ column: Int) -> Bool {
    replacementTarget(row, column) != nil
  }

  func chooseReplacement(row: Int, column: Int) {
    guard ready, let window = tab.window, let source = replacementTarget(row, column)?.source,
      table.selectedRow == row else { return }
    finishEditor()
    let id = draft?.id
    let dialog = NSOpenPanel()
    dialog.allowsMultipleSelection = false
    dialog.canChooseDirectories = false
    dialog.beginSheetModal(for: window) { [weak self] result in
      guard result == .OK, let url = dialog.url, let self, self.draft?.id == id,
        self.tab.workspace?.current === self.tab, self.tab.workspace?.owner?.active === self.tab.workspace,
        source.matches(self.tab), self.table.selectedRow == row else { return }
      do {
        let file = try TransferFile(url)
        if let ref = self.rows[row][column] as? DeferredCell, ref.lookup != nil,
          let snapshot = self.tab.tableSnapshot {
          self.captureOriginal(file, stream: FieldStream(source: snapshot.source, ref: ref),
            source: source, row: row, column: column, snapshot: snapshot.snapshotID)
        } else {
          try self.stageFile(file, row: row, column: column)
        }
      } catch { self.note(error.localizedDescription, problem: true) }
    }
  }

  /// 从右键菜单直接替换时也要在暂存前取得原值。只读一字节即可让后台固化整格。
  private func captureOriginal(_ file: TransferFile, stream: FieldStream, source: GridSource,
    row: Int, column: Int, snapshot: UUID) {
    tab.cancelSelectionRead()
    let token = Progress(totalUnitCount: -1)
    let selected = MarkdownSelection(tab)
    let draftID = draft?.id
    tab.selectionRead = (token, tab.summary.stringValue)
    tab.summary.stringValue = L("large.read")
    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak pane = tab] in
      let result = Result { try stream.data(0..<1, progress: token) }
      DispatchQueue.main.async { [weak self, weak pane] in
        guard let self, let pane, pane.selectionRead?.progress === token else { return }
        pane.cancelSelectionRead()
        guard self.ready, self.draft?.id == draftID, self.editor == nil, source.matches(pane),
          selected == MarkdownSelection(pane), pane.tableSnapshot?.snapshotID == snapshot else { return }
        do {
          _ = try result.get()
          try self.stageFile(file, row: row, column: column)
        } catch { self.note(error.localizedDescription, problem: true) }
      }
    }
  }

  func stageFile(_ file: TransferFile, row: Int, column: Int) throws {
    guard let (source, rule) = replacementTarget(row, column), table.selectedRow == row,
      draft?.source.matches(tab) != false, editor == nil else { throw PierError(L("row.stale")) }
    guard file.size <= FieldParameter.uploadLimit else { throw PierError(L("field.uploadLimit")) }
    let raw = rows[row][column]
    let ref = raw as? DeferredCell
    let original = ref.flatMap { marker in tab.tableSnapshot.map { FieldStream(source: $0.source, ref: marker) } }
    let binary = rule.type == .binary || ref?.kind == .binary || (raw as? BinaryCell)?.textStorage == false
    if draft == nil {
      do { draft = Draft(source: source, row: row, model: try source.mutation(.update, row: rows[row])) }
      catch let issue as RowMutation.Issue { throw PierError(L(issue.key)) }
    }
    draft?.model.inputs[column] = .init(mode: .omit)
    draft?.replacements[column] = FieldReplacement(file: file, binary: binary, original: original)
    reloadCell(row, field: column)
    note()
  }

  func withDraft(_ row: Int, _ column: Int, source: GridSource, use: @escaping (GridEditing) -> Void) {
    if let draft {
      guard draft.row == row, draft.source.matches(tab) else { return }
      guard draft.model.action == .update, draft.model.columns[column].original == nil else {
        use(self)
        return
      }
      let id = draft.id
      tab.withValues([rows[row]], columns: [column]) { [weak self] tab, records in
        guard let self, self.ready, self.draft?.id == id, self.editor == nil,
          source.matches(tab), self.table.selectedRow == row, let value = records.first?[column],
          !(value is DeferredCell) else { return }
        self.draft?.model.loadOriginal(FieldValue(value), at: column)
        use(self)
      }
      return
    }
    guard rows.indices.contains(row) else { return }
    resolve([rows[row]], source: source, updating: [column]) { editor, data in
      guard let record = data.first, editor.table.selectedRow == row else { return }
      let model = try source.mutation(.update, row: record)
      editor.draft = Draft(source: source, row: row, model: model)
      use(editor)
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
    _ values: Cells, source: GridSource, updating columns: IndexSet? = nil,
    action: @escaping (GridEditing, Cells) throws -> Void
  ) {
    let accept: (QueryPane, Cells) -> Void = { [weak self] tab, records in
      guard let self, self.ready, self.draft == nil, source.matches(tab) else { return }
      do { try action(self, records) } catch let issue as RowMutation.Issue {
        self.note(L(issue.key), problem: true)
      } catch { self.note(error.localizedDescription, problem: true) }
    }
    // UPDATE 只需要行键和修改列的原值。复制行和删除仍要求完整数据。
    let needed = columns.map { $0.union(IndexSet(source.keys)) } ?? IndexSet(source.fields.indices)
    tab.withValues(values, columns: needed, use: accept)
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
    // Isolate just the active input from the table's backing layer.
    box.wantsLayer = true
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
      self.draft?.replacements[index] = nil
      self.draft?.model.stage(input, at: index)
      self.reloadCell(draft.row, field: index)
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
    if let draft, draft.model.action == .update && !draft.dirty && editor == nil {
      self.draft = nil
      needsManualSave = false
    }
    update()
  }

  func finishEditor(cancel: Bool = false) {
    guard let input = editor, let draft else { return }
    let text = input.currentEditor()?.string ?? input.stringValue
    let modified = !cancel && (editorChanged || !text.utf8.elementsEqual(originalInput.utf8))
    input.delegate = nil
    editor = nil
    editorChanged = false
    input.abortEditing()
    (input.superview as? ChoiceInput)?.dismissDate()
    input.superview?.removeFromSuperview()
    if modified {
      self.draft?.replacements[editingColumn] = nil
      self.draft?.model.stage(.init(mode: .text, text: text), at: editingColumn)
      message = ""
      error = false
    }
    endEmptyDraft()
    if modified { reloadCell(draft.row, field: editingColumn) }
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
      if draft.model.action == .insert && !draft.dirty { discard() }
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
    if table.acceptsGridInput && canLeave() { view.selectRowIndexes(IndexSet(rows.indices), byExtendingSelection: false) }
    return true
  }

  /// AppKit range extensions can bypass the normal row click.
  func selection(in view: NSTableView, proposed: IndexSet) -> IndexSet {
    guard isTable(view) else { return proposed }
    if saving || table.waitingRows != nil { return view.selectedRowIndexes }
    if let draft { return IndexSet(integer: draft.row) }
    return proposed.count > 1 ? proposed.intersection(IndexSet(rows.indices)) : proposed
  }
}
