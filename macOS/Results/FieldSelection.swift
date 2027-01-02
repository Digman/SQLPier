import AppKit

struct FieldSelection {
  let name: String, type: String, subtitle: String
  let value: FieldValue, edit: FieldEdit?
  let legacy: Bool
  let row: Int, column: Int, columnCount: Int
  let previewTarget: String?
  let generation: Int, request: Int, page: Int, set: Int
  let job: String
  let reference: DeferredCell?
  let stream: FieldStream?

  /// A grid sheet returns a value to the staged row. Column navigation and
  /// standalone UPDATE generation belong to the ordinary viewer only.
  init(draft: GridEditing.Draft, index: Int, tab: QueryPane) {
    let model = draft.model
    let field = model.columns[index]
    name = field.name
    type = field.type
    subtitle =
      model.target + "  ›  "
      + L(
        "field.source",
        [
          "row": String((draft.source.preview?.offset ?? 0) + draft.row + 1)
        ])
    row = draft.row
    column = index
    columnCount = model.columns.count
    previewTarget = draft.source.preview?.shape.target
    generation = tab.generation
    request = tab.requestNumber
    page = tab.page
    set = tab.set
    job = tab.job
    reference = nil
    stream = nil
    legacy = false
    // Seed the editor for an omitted value without staging a change to DEFAULT.
    // An actual SQL NULL still opens with its NULL toggle checked.
    let blank: FieldValue = field.rule.type == .binary ? .binary(Data()) : .text("")
    value = model.displayValue(at: index) ?? blank
    edit = FieldEdit(
      target: model.target, column: name, lite: model.lite, original: value,
      keys: [], nullable: field.rule.nullable, type: field.rule.type, inlineLimit: model.inlineLimit
    )
  }

  init?(tab: QueryPane, row: Int, column: Int, resolved: Any? = nil) {
    self.row = row
    self.column = column
    generation = tab.generation
    request = tab.requestNumber
    page = tab.page
    set = tab.set
    if tab.previewActive, let target = tab.previewTarget {
      let table = tab.preview.table
      guard table.tableColumns.indices.contains(column),
        let i = Int(table.tableColumns[column].identifier.rawValue),
        tab.preview.rows.indices.contains(row), tab.preview.rows[row].indices.contains(i)
      else { return nil }
      previewTarget = target
      name = table.tableColumns[column].title
      columnCount = table.numberOfColumns
      let offset = tab.mode == "classic.table_data" ? tab.tableBar.request?.offset ?? 0 : 0
      subtitle = target + "  ›  " + L("field.source", ["row": String(offset + row + 1)])
      let raw = tab.preview.rows[row][i]
      let ref = raw as? DeferredCell
      let source = tab.mode == "classic.table_data" ? tab.tableSnapshot?.source : nil
      job = source?.job ?? ""
      reference = ref
      if let ref {
        guard let source, source.tableCache != nil, ref.column == i, ref.sourcePage != nil else { return nil }
        stream = resolved == nil ? FieldStream(source: source, ref: ref) : nil
        value = resolved.map(FieldValue.init) ?? .null
      } else {
        guard resolved == nil else { return nil }
        stream = nil
        value = FieldValue(raw)
      }
      let types = tab.preview.fieldTypes
      type = types.indices.contains(i) ? types[i] : (value.binary || ref?.kind == .binary ? L("field.binary") : "")
      // A preview neither owns a live editable row nor borrows the SQL result's keys.
      edit = nil
      legacy = false
      return
    }
    guard tab.canUseGrid, tab.display.indices.contains(row), tab.cols.indices.contains(column),
      tab.display[row].count == tab.cols.count
    else { return nil }
    previewTarget = nil
    job = tab.job
    columnCount = tab.cols.count
    var values = tab.display[row]
    let ref = values[column] as? DeferredCell
    reference = ref
    if let resolved, ref != nil { values[column] = resolved }
    let pending = resolved == nil ? ref : nil
    stream = pending.map { FieldStream(source: tab.resultPage, ref: $0) }
    let raw = pending == nil ? FieldValue(values[column]) : .null
    value = raw
    name = tab.cols[column]
    let base = tab.tableResult && !tab.tableName.isEmpty
    let metadata =
      base && tab.fields.count == tab.cols.count && tab.fields.allSatisfy { $0.count >= 4 }
      && tab.fields.map { cellText($0[0]) }.elementsEqual(tab.cols, by: SQL.sameName)
    let field = metadata ? tab.fields[column] : []
    type =
      metadata
      ? cellText(field[1]) : (raw.binary || pending?.kind == .binary ? L("field.binary") : "")
    let source = base ? [tab.dbName, tab.tableName] : [tab.dbName, tab.caption]
    subtitle = (source.filter { !$0.isEmpty } + [L("field.source", ["row": String(row + 1)])])
      .joined(separator: "  ›  ")
    legacy = !tab.typedPage
    edit = pending == nil ? tab.fieldEdit(values, column: column) : nil
  }

  func matches(_ tab: QueryPane) -> Bool {
    if let previewTarget {
      guard tab.previewActive, tab.requestNumber == request, !tab.closedSession,
        let ws = tab.workspace, ws.current === tab, ws.activeTool == nil, ws.owner?.active === ws,
        SQL.sameName(tab.previewTarget, previewTarget),
        let current = FieldSelection(tab: tab, row: row, column: column)
      else { return false }
      guard SQL.sameName(current.name, name), current.reference == reference, current.job == job else { return false }
      return reference != nil || current.value == value
    }
    guard !tab.previewActive, tab.generation == generation, tab.job == job, tab.set == set,
      tab.page == page,
      tab.requestNumber == request, let ws = tab.workspace, ws.current === tab, ws.activeTool == nil,
      ws.owner?.active === ws,
      SQL.sameName(ws.database, tab.dbName), !tab.closedSession,
      tab.display.indices.contains(row), tab.display[row].indices.contains(column),
      (tab.display[row][column] as? DeferredCell) == reference,
      let current = FieldSelection(
        tab: tab, row: row, column: column,
        resolved: reference != nil && stream == nil ? value.gridValue : nil),
      SQL.sameName(current.name, name), stream != nil || current.type == type,
      current.value == value
    else { return false }
    if let edit {
      guard let next = current.edit, SQL.sameName(edit.target, next.target),
        next.keys.elementsEqual(edit.keys, by: { SQL.sameName($0.0, $1.0) && $0.1 == $1.1 }),
        edit.nullable == next.nullable, edit.number == next.number, edit.keyNumbers == next.keyNumbers
      else { return false }
    }
    return true
  }
}

struct FieldRule {
  let nullable: Bool
  let type: FieldIcon
  let generated: Bool

  init?(_ field: [Any], primary: Bool, lite: Bool) {
    guard field.count >= (lite ? 5 : 6) else { return nil }
    let extra = field.count > 5 ? cellText(field[5]).uppercased() : ""
    generated = ["STORED GENERATED", "VIRTUAL GENERATED", "PERSISTENT GENERATED"].contains {
      extra.contains($0)
    }
    nullable =
      !primary && (lite ? cellText(field[2]) == "0" : cellText(field[2]).uppercased() == "YES")
    type = FieldIcon.type(cellText(field[1]))
  }
}

extension QueryPane {
  var resultPage: ResultPage { ResultPage(job: job, set: set, page: page) }

  /// The typed directory can supersede the equality lookup used to open
  /// a tab. A pinned result outside the window is rebound by CatalogBrowser.
  func catalogAllowsTable(_ name: String, in database: String) -> Bool {
    guard let service = workspace?.directory?.service,
      SQL.sameName(service.database, database)
    else { return true }
    if let kind = service.knownKind(name) { return kind == "table" }
    if service.page?.verified != true { return true }
    return SQL.sameName(dbName, database) && SQL.sameName(tableName, name)
      && catalogObject?.kind == "table"
  }

  var baseTableMetadata: Bool {
    tableResult && !isView && !tableName.isEmpty && !closedSession && !sessionLost
      && catalogAllowsTable(tableName, in: dbName)
      && !fields.isEmpty && cols.count == fields.count && fields.allSatisfy { $0.count >= (profile.lite ? 5 : 6) }
      && fields.map { cellText($0[0]) }.elementsEqual(cols, by: { $0.utf8.elementsEqual($1.utf8) })
  }
  func rule(_ column: Int) -> FieldRule? {
    guard fields.indices.contains(column) else { return nil }
    return FieldRule(fields[column], primary: pk.contains(column), lite: profile.lite)
  }
  func fieldEdit(_ values: [Any], column: Int) -> FieldEdit? {
    guard canUseGrid, baseTableMetadata, typedPage, !profile.flag("readonly"),
      values.count == cols.count, let rule = rule(column), !rule.generated,
      !(values[column] is DeferredCell), !pk.isEmpty,
      pk.allSatisfy({
        values.indices.contains($0) && !(values[$0] is NSNull) && !(values[$0] is DeferredCell)
      })
    else { return nil }
    return FieldEdit(
      target: target, column: cols[column], lite: profile.lite,
      original: FieldValue(values[column]),
      keys: pk.map { (cols[$0], FieldValue(values[$0])) }, nullable: rule.nullable, type: rule.type,
      otherBytes: values.indices.reduce(0) { sum, i in
        if i == column { return sum }
        if values[i] is DeferredCell { return sum }
        return sum + FieldValue(values[i]).pageBytes(lite: profile.lite, inlineLimit: inlineLimit)
      }, inlineLimit: inlineLimit,
      number: profile.lite ? nil : MySQLNumber(cellText(fields[column][1])),
      keyNumbers: profile.lite ? [] : pk.map { MySQLNumber(cellText(fields[$0][1])) })
  }

  func inspect(row: Int, column: Int) {
    if let fieldSheet { fieldSheet.panel.makeKeyAndOrderFront(nil); return }
    guard let parent = window, parent.attachedSheet == nil, let owner = workspace?.owner,
      let selection = FieldSelection(tab: self, row: row, column: column)
    else { return }
    let viewer = FieldSheet(self, selection: selection)
    fieldSheet = viewer
    viewer.panel.present(in: owner, for: self, retaining: viewer, cancel: { [weak viewer] in
      viewer?.cancel()
    }) { [weak self] _ in
      self?.fieldSheet = nil
    }
    viewer.panel.makeFirstResponder(viewer.text)
  }
}
