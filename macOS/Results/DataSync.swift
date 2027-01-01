import AppKit

extension QueryPane {
  var canCompareData: Bool {
    guard workspace?.activeTool == nil, !gridEditing.pending, !gridEditing.hasEdits,
      !closedSession, !running, !pageLoading, !pendingStart else { return false }
    if mode == "classic.table_data" {
      return previewActive && !previewLoading && tableSnapshot?.typed == true
    }
    return canUseGrid && typedPage
  }

  var comparisonDestination: GridSource? { profile.str("id") == "demo" ? nil : GridSource(self) }

  var comparisonPrimary: [Int] {
    if mode == "classic.table_data", let table = tableSnapshot {
      return table.fields.count == table.columns.count ? RowKey.primary(table.fields) : []
    }
    return baseTableMetadata ? RowKey.primary(fields) : []
  }
}

/// Reading a snapshot never promotes an arbitrary SELECT to a writable table.
/// A new request for the same page also invalidates its original destination.
struct ComparisonInput {
  let name: String
  let columns: [String]
  let rows: Cells
  let primary: [Int]
  let source: ResultPage
  let version: Int
  let snapshot: UUID?
  let destination: GridSource?
  let lite: Bool

  init(_ pane: QueryPane) {
    let context = [pane.profile.str("name"), pane.dbName].filter { !$0.isEmpty }
      .joined(separator: " / ")
    version = pane.gridVersion
    lite = pane.profile.lite
    destination = pane.comparisonDestination
    primary = pane.comparisonPrimary
    if pane.mode == "classic.table_data", let table = pane.tableSnapshot {
      source = table.source
      snapshot = table.snapshotID
      name = context + " / " + table.request.shape.table + " · " + table.range
      columns = table.columns
      rows = table.rows
    } else {
      source = pane.resultPage
      snapshot = nil
      let page = L("compare.page", [
        "page": String(pane.page + 1), "rows": String(pane.display.count), "total": String(pane.rows.count),
      ])
      name = context + " / " + pane.caption + " · " + page
      columns = pane.cols
      rows = pane.display
    }
  }
}

final class ComparisonTarget {
  weak var pane: QueryPane?
  let source: GridSource?
  let lite: Bool
  private let snapshot: UUID?
  private let page: ResultPage?
  private let version: Int
  var workspace: Workspace? { pane?.workspace }

  init(_ pane: QueryPane, input: ComparisonInput) {
    self.pane = pane
    source = input.destination
    lite = input.lite
    snapshot = input.snapshot
    page = input.snapshot == nil ? input.source : nil
    version = input.version
  }

  // 只读来源没有可写的 GridSource，也必须验证原来的结果页或表快照。
  func matches(_ current: QueryPane) -> Bool {
    guard pane === current, !current.closedSession, !current.running, !current.pendingStart,
      !current.pageLoading, !current.previewLoading, !current.gridEditing.pending else { return false }
    if let snapshot {
      return current.previewActive && current.mode == "classic.table_data"
        && current.tableSnapshot?.snapshotID == snapshot
    }
    return current.canUseGrid && current.resultPage == page && current.gridVersion == version
  }
}

private extension ComparedValue {
  var field: FieldValue {
    switch self {
    case .null: return .null
    case .text(let bytes):
      if let string = String(exactBytes: bytes) { return .text(string) }
      return .encodedText(bytes)
    case .blob(let bytes): return .binary(bytes)
    case .integer(let value): return .number(.integer(value))
    case .real(let value): return .number(.real(value))
    }
  }
}

/// Only explicit selections are translated. A missing row on a filtered page
/// never implies a delete. Right-only rows require a separate delete command.
struct DataSync {
  let target: String
  let fields: Cells
  let primary: [Int]
  let lite: Bool

  func canMatch(_ delta: ResultDifference, key: [Int]) -> Bool {
    guard !primary.isEmpty, key == primary, delta.a.primary == primary, delta.b.primary == primary,
      fields.count == delta.width, !target.isEmpty else { return false }
    return fields.indices.allSatisfy { i in
      let field = fields[i]
      return field.count >= (lite ? 5 : 6) && delta.common(i)
        && SQL.sameName(cellText(field[0]), delta.b.columns[i])
        && (cellText(field[3]) == "PRI") == primary.contains(i)
    }
  }

  func plan(_ delta: ResultDifference, key: [Int], selected: [ResultDifference.Pair],
    deleting: Bool) throws -> SyncPreview
  {
    guard canMatch(delta, key: key) else { throw PierError(L("sync.keys")) }
    guard RowBudget.changes.contains(selected.count) else { throw PierError(L("row.batchLimit")) }
    let names = delta.b.columns
    let builder = RowStatements(target: target, names: names, keys: primary, lite: lite,
      types: fields.map { cellText($0[1]) })
    let rules = try fields.indices.map { i -> FieldRule in
      guard let rule = FieldRule(fields[i], primary: primary.contains(i), lite: lite),
        !rule.generated || !primary.contains(i) else { throw PierError(L("sync.keys")) }
      return rule
    }
    let generated = IndexSet(rules.indices.filter { rules[$0].generated })
    var inserts = [[FieldValue]](), deletes = [[FieldValue]]()
    var result = SyncPreview()
    for pair in selected {
      if deleting {
        guard pair.status == .right, let j = pair.right else { throw PierError(L("sync.right")) }
        deletes.append(delta.b.rows[j].map(\.field))
        continue
      }
      guard let i = pair.left, pair.status == .left || pair.status == .changed else {
        throw PierError(L("sync.choose"))
      }
      let source = delta.a.rows[i].map(\.field)
      for col in source.indices where !generated.contains(col) {
        if !rules[col].nullable && source[col] == .null { throw RowMutation.Issue("field.nullNo", col) }
        if case .encodedText = source[col], !lite { throw RowMutation.Issue("row.encoded", col) }
      }
      if let j = pair.right {
        let original = delta.b.rows[j].map(\.field)
        let writable = pair.changed.filter { !generated.contains($0) }
        guard !writable.isEmpty else { throw PierError(L("row.noWrite")) }
        // 差异视图保留原文，仅生成草稿时按目标列排除等值小数。
        let changes = writable.filter { col in
          builder.number(col)?.sameDecimal(source[col], original[col]) != true
        }.map { ($0, RowMutation.Assignment.literal(source[$0])) }
        if changes.isEmpty { continue }
        try result.append(builder.update(changes, records: [original], budget: result.remaining))
        result.updated += 1
      } else {
        inserts.append(source)
      }
    }
    if !inserts.isEmpty {
      let copied = GridTransfer(names: names, rows: inserts)
      try result.append(copied.insert(target, columns: names, selected: [], generated: generated, lite: lite))
      result.inserted = inserts.count
    }
    if !deletes.isEmpty {
      try result.append(builder.delete(deletes))
      result.deleted = deletes.count
    }
    guard !result.sql.isEmpty else { throw PierError(L("row.noChange")) }
    return result
  }
}

struct SyncPreview {
  private(set) var sql = ""
  var inserted = 0, updated = 0, deleted = 0
  var remaining: Int { RowBudget.bytes - sql.utf8.count }

  mutating func append(_ statement: String) throws {
    let gap = sql.isEmpty ? "" : "\n\n"
    guard !statement.isEmpty, statement.utf8.count + gap.utf8.count <= remaining else {
      throw PierError(L("field.sqlLimit"))
    }
    sql += gap + statement
  }

  func review(in ws: Workspace, target: String, schema: Bool = false, valid: () -> Bool) {
    guard !sql.isEmpty, valid() else { notice(L("structure.changed")); return }
    let view = NSTextView()
    let area = scrollPane(view, horizontal: false)
    area.box(0, 0, 628, 265)
    view.isEditable = false
    view.isRichText = false
    view.isVerticallyResizable = true
    view.autoresizingMask = [.width]
    view.textContainer?.widthTracksTextView = true
    view.textContainerInset = NSSize(width: 8, height: 8)
    view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    view.string = sql
    view.scrollToBeginningOfDocument(nil)
    let counts = L(schema ? "sync.schemaScope" : "sync.scope", [
      "new": String(inserted), "change": String(updated), "delete": String(deleted),
    ])
    let form = FormDialog(L("sync.title"), target + "\n" + counts, confirm: L("sync.open"),
      content: area, symbol: "arrow.right.doc.on.clipboard", resizable: true)
    guard form.run() else { return }
    guard valid(), let owner = ws.owner else { notice(L("structure.changed")); return }
    if owner.peer === ws { owner.selectFocus(ws) }
    else if owner.active !== ws { owner.activate(ws) }
    ws.newTab(sql: sql, title: L("sync.sql"), draft: true)
  }
}
