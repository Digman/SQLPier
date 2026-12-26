import AppKit

private final class SuggestionTable: NSTableView {
  var pick: ((Int) -> Void)?
  override var acceptsFirstResponder: Bool { false }
  override func mouseDown(with event: NSEvent) {
    let index = row(at: convert(event.locationInWindow, from: nil))
    if index >= 0 { pick?(index) }
  }
}

private final class SuggestionCell: NSTableCellView {
  private let symbol = NSImageView()
  private let name = label("", 12, .medium)
  private let detail = label("", 11)
  private var condition = false
  override init(frame: NSRect) {
    super.init(frame: frame)
    name.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
    name.textColor = Design.text
    detail.textColor = Design.muted
    detail.alignment = .right
    add(symbol, name, detail)
  }
  required init?(coder: NSCoder) { fatalError() }

  func use(_ candidate: SQLCandidate) {
    let icon: String
    let tint: NSColor
    switch candidate.kind {
    case .database: (icon, tint) = ("cylinder", Design.keyword)
    case .table: (icon, tint) = ("tablecells", Design.positive)
    case .view: (icon, tint) = ("rectangle.on.rectangle", Design.positive)
    case .column: (icon, tint) = ("rectangle.split.3x1", Design.glyph)
    case .key: (icon, tint) = ("key", Design.number)
    case .alias, .condition: (icon, tint) = ("link", Design.positive)
    case .snippet: (icon, tint) = ("chevron.left.forwardslash.chevron.right", Design.accent)
    case .function: (icon, tint) = ("function", Design.positive)
    case .keyword: (icon, tint) = ("chevron.left.chevron.right", Design.keyword)
    case .type: (icon, tint) = ("square.stack", Design.number)
    }
    let key = "suggest." + candidate.kind.rawValue
    let category = L(key)
    symbol.image = NSImage(systemSymbolName: icon, accessibilityDescription: category)?
      .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
    symbol.contentTintColor = tint
    condition = candidate.kind == .condition
    name.stringValue = candidate.displayName
    if let table = candidate.sourceTable {
      detail.stringValue = [candidate.detail, table].filter { !$0.isEmpty }.joined(separator: " · ")
    } else {
      detail.stringValue = candidate.detail.isEmpty ? category : candidate.detail
    }
    toolTip = name.stringValue + "  " + detail.stringValue
    setAccessibilityLabel(toolTip)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let width = bounds.width
    let center = bounds.midY
    symbol.box(9, center - 7, 14, 14)
    let available = max(0, width - 50)
    // 长关联条件优先显示完整谓词；图标、辅助说明和悬停提示仍保留类型。
    let required = name.intrinsicContentSize.width + 6
    detail.isHidden = condition && required + detail.intrinsicContentSize.width + 8 > available
    let titleWidth = detail.isHidden ? available : min(available * 0.74, max(available * 0.37, required))
    name.box(31, center - 8, titleWidth, 16)
    detail.box(40 + titleWidth, center - 8, available - titleWidth, 16)
  }
}

/// A view inside the key window avoids taking key status from the SQL editor
/// or creating an extra floating window when the app is hidden or minimized.
final class SQLSuggestions: NSView, NSTableViewDataSource, NSTableViewDelegate {
  private let table = SuggestionTable()
  private let column = NSTableColumn(identifier: .init("completion"))
  private let signature = label("")
  private lazy var list = scrollPane(table, horizontal: false)
  private let backdrop = NSVisualEffectView()
  private var rows = [SQLCandidate]()
  private var moved = false
  var choice: SQLCandidate? {
    rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
  }
  var accept: ((SQLCandidate) -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.15
    layer?.shadowOffset = NSSize(width: 0, height: -2)
    layer?.shadowRadius = 7
    backdrop.material = .popover
    backdrop.state = .active
    backdrop.blendingMode = .withinWindow
    backdrop.wantsLayer = true
    backdrop.layer?.cornerRadius = 9
    backdrop.layer?.masksToBounds = true
    backdrop.layer?.borderWidth = 0.7
    backdrop.layer?.borderColor = NSColor.separatorColor.cgColor
    table.style = .plain
    table.addTableColumn(column)
    table.headerView = nil
    table.rowHeight = 24
    table.rowSizeStyle = .custom
    table.intercellSpacing = .zero
    table.backgroundColor = .clear
    table.dataSource = self
    table.delegate = self
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    table.pick = { [weak self] index in
      guard let self, self.rows.indices.contains(index) else { return }
      self.accept?(self.rows[index])
    }
    table.setAccessibilityLabel(L("editor.automatic"))
    list.drawsBackground = false
    list.borderType = .noBorder
    signature.lineBreakMode = .byTruncatingTail
    add(backdrop)
    backdrop.add(signature, list)
  }
  required init?(coder: NSCoder) { fatalError() }

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    let id = NSUserInterfaceItemIdentifier("assist-row")
    let view = table.makeView(withIdentifier: id, owner: nil) as? SidebarRow ?? SidebarRow()
    view.identifier = id
    return view
  }
  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let id = NSUserInterfaceItemIdentifier("assist-word")
    let view = table.makeView(withIdentifier: id, owner: nil) as? SuggestionCell
      ?? SuggestionCell(frame: .zero)
    view.identifier = id
    view.use(rows[row])
    return view
  }

  func move(_ change: Int) {
    guard !rows.isEmpty else { return }
    let index = (max(0, table.selectedRow) + change + rows.count) % rows.count
    table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
    table.scrollRowToVisible(index)
    moved = true
  }

  func close() {
    removeFromSuperview()
    rows.removeAll(keepingCapacity: true)
    table.reloadData()
    moved = false
  }

  func present(_ items: [SQLCandidate], hint: SQLSignature?, in editor: Editor) {
    guard let window = editor.window, let host = window.contentView, !items.isEmpty || hint != nil
    else { close(); return }
    let caret = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
    let marker = host.convert(window.convertFromScreen(caret), from: nil)
    let below = host.isFlipped ? host.bounds.maxY - marker.maxY : marker.minY - host.bounds.minY
    let above = host.isFlipped ? marker.minY - host.bounds.minY : host.bounds.maxY - marker.maxY
    let available = max(above, below) - 12
    let top: CGFloat = hint == nil ? 0 : 29
    let maxRows = min(items.count, 8, max(0, Int((available - top - 10) / table.rowHeight)))
    guard maxRows > 0 || (hint != nil && available >= top) else { close(); return }
    let h = top + (maxRows > 0 ? CGFloat(maxRows) * table.rowHeight + 10 : 0)
    let width = min(host.bounds.width - 16, maxRows > 0 ? 406 : max(220, min(495,
      CGFloat(hint?.title.utf16.count ?? 0) * 7.5 + 32)))
    let x = max(8, min(marker.minX - 30, host.bounds.maxX - width - 8))
    let preferBelow = below >= h + 12 || below >= above
    let y = preferBelow == host.isFlipped ? marker.maxY + 4 : marker.minY - h - 4
    box(x, y, width, h)
    backdrop.frame = bounds
    signature.isHidden = hint == nil
    if let hint {
      let value = NSMutableAttributedString(
        string: hint.title, attributes: [
          .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
          .foregroundColor: Design.text,
        ])
      if let r = hint.emphasis {
        value.addAttributes([
          .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold),
          .foregroundColor: Design.accent,
        ], range: r)
      }
      signature.attributedStringValue = value
      signature.toolTip = hint.title
      signature.box(11, h - 24, width - 22, 19)
    }
    let previous = moved ? choice : nil
    rows = maxRows > 0 ? items : []
    list.isHidden = rows.isEmpty
    list.box(4, 5, width - 8, CGFloat(maxRows) * table.rowHeight)
    column.width = list.contentSize.width
    table.reloadData()
    if !rows.isEmpty {
      let selected = previous.flatMap { old in
        rows.firstIndex { $0.kind == old.kind && SQL.sameName($0.displayName, old.displayName) }
      } ?? 0
      table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
      table.scrollRowToVisible(selected)
    }
    if superview !== host { host.addSubview(self, positioned: .above, relativeTo: nil) }
  }
}
