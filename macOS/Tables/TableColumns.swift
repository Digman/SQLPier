import AppKit
import CryptoKit

/// Presentation preferences contain only source ordinals and measurements.
/// The key changes on column rename/reorder and never stores a host or column name.
struct TableColumnLayout: Codable, Equatable {
  var order: [Int]
  var widths: [CGFloat]
  var hidden: [Int]
  var pinned: Int?

  static func key(profile: String, target: String, names: [String]) -> String {
    let components = [profile, target] + names
    let data = (try? JSONEncoder().encode(components)) ?? Data()
    return "columns." + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  func valid(_ count: Int) -> Bool {
    guard count > 0, order.count == count, Set(order) == Set(0..<count),
      widths.count == count, widths.allSatisfy({ $0.isFinite && (20...8192).contains($0) }),
      Set(hidden).isSubset(of: Set(order)), Set(hidden).count < count else { return false }
    if let pinned { return pinned == order.first && !hidden.contains(pinned) }
    return true
  }
}

extension PreviewTable {
  /// Field operations use the source index. AppKit hits and highlighting use display indices.
  func sourceIndex(_ visual: Int) -> Int {
    guard tableColumns.indices.contains(visual) else { return visual }
    return Int(tableColumns[visual].identifier.rawValue) ?? visual
  }
  func visualIndex(_ source: Int) -> Int {
    let index = column(withIdentifier: NSUserInterfaceItemIdentifier(String(source)))
    return index < 0 ? source : index
  }
  var visibleFields: [Int] {
    tableColumns.compactMap { $0.isHidden ? nil : Int($0.identifier.rawValue) }
  }
}

final class TableColumns: NSObject {
  private weak var table: PreviewTable?
  private var key: String?
  private var defaults: [CGFloat] = []
  private var applying = false
  private var write: DispatchWorkItem?
  private var frozen: PinnedColumn?
  private weak var revealed: NSTableColumn?
  private(set) var pinned: Int?

  init(_ table: PreviewTable) {
    self.table = table
    super.init()
    for notice in [NSTableView.columnDidResizeNotification, NSTableView.columnDidMoveNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(layoutChanged),
        name: notice, object: table)
    }
  }

  func begin() {
    applying = true
    key = nil
    revealed = nil
    frozen?.removeFromSuperview()
    frozen = nil
    pinned = nil
    table?.allowsColumnReordering = false
  }

  func restore(_ page: TablePreview) {
    defer { applying = false }
    guard let table, let tab = table.output else { return }
    table.allowsColumnReordering = true
    defaults = table.tableColumns.map(\.width)
    guard previewFolder == nil else { return }
    let id = TableColumnLayout.key(profile: tab.profile.str("id"), target: page.request.shape.target,
      names: page.columns)
    key = id
    guard let data = Preferences.storage.data(forKey: id),
      let layout = try? JSONDecoder().decode(TableColumnLayout.self, from: data),
      layout.valid(table.numberOfColumns) else { return }
    apply(layout)
  }

  private func apply(_ state: TableColumnLayout) {
    guard let table else { return }
    for (i, field) in state.order.enumerated() {
      let previous = table.visualIndex(field)
      if i != previous { table.moveColumn(previous, toColumn: i) }
      let column = table.tableColumns[i]
      column.width = state.widths[i]
      column.isHidden = state.hidden.contains(field)
    }
    table.fieldColumn = table.tableColumns.firstIndex { !$0.isHidden } ?? 0
    setPin(state.pinned)
    table.needsLayout = true
  }

  func reset() {
    guard let table, defaults.count == table.numberOfColumns else { return }
    applying = true
    revealed = nil
    defer { applying = false }
    apply(TableColumnLayout(order: Array(defaults.indices), widths: defaults, hidden: [], pinned: nil))
    write?.cancel()
    if let key { Preferences.storage.removeObject(forKey: key) }
    table.scrollColumnToVisible(0)
  }

  /// 查找只临时显示命中列，不改变用户保存的隐藏状态。
  func revealForFind(_ column: NSTableColumn) {
    if revealed === column { return }
    endFind()
    guard column.isHidden else { return }
    revealed = column
    column.isHidden = false
    table?.needsLayout = true
  }

  func endFind() {
    guard let revealed else { return }
    self.revealed = nil
    guard let table, let index = table.tableColumns.firstIndex(of: revealed) else { return }
    revealed.isHidden = true
    table.needsLayout = true
    if table.fieldColumn == index {
      table.fieldColumn = table.tableColumns.firstIndex { !$0.isHidden } ?? 0
    }
  }

  func hide(_ field: Int, _ hidden: Bool) {
    guard let table, !hidden || table.visibleFields.count > 1 else { return }
    let index = table.visualIndex(field)
    guard table.tableColumns.indices.contains(index) else { return }
    if hidden && pinned == field { setPin(nil) }
    if table.tableColumns[index] === revealed || (hidden && table.visibleFields.count == 2) {
      revealed = nil
    }
    table.tableColumns[index].isHidden = hidden
    if hidden && table.fieldColumn == index {
      table.fieldColumn = table.tableColumns.firstIndex { !$0.isHidden } ?? 0
    }
    layoutChanged()
  }

  func pin(_ field: Int?) {
    guard let table else { return }
    if let field {
      let from = table.visualIndex(field)
      guard table.tableColumns.indices.contains(from) else { return }
      if table.tableColumns[from] === revealed { revealed = nil }
      table.tableColumns[from].isHidden = false
      if from != 0 { table.moveColumn(from, toColumn: 0) }
      table.scrollColumnToVisible(0)
    }
    setPin(field)
    layoutChanged()
  }
  private func setPin(_ field: Int?) {
    frozen?.removeFromSuperview()
    frozen = nil
    pinned = field
    if let field, let table, let scroll = table.enclosingScrollView {
      let view = PinnedColumn(table: table, field: field)
      scroll.addSubview(view)
      frozen = view
      view.refresh()
    }
  }

  func updatePin() { frozen?.refresh() }

  // AppKit can align a match with the left edge, behind the pinned overlay.
  // Correct only the obscured part, keeping the selected row and vertical offset.
  func uncover(_ visual: Int) {
    guard let table, let frozen, !frozen.isHidden, let clip = table.enclosingScrollView?.contentView else { return }
    let target = table.rect(ofColumn: visual)
    let overlap = table.convert(frozen.bounds, from: frozen).maxX - target.minX
    guard !target.isEmpty, overlap > 0 else { return }
    // The clip can start above row zero to leave room for the header.
    // visibleRect may already have clipped that negative offset to zero.
    let origin = clip.bounds.origin
    table.scroll(NSPoint(x: max(0, origin.x - overlap), y: origin.y))
  }

  func covers(_ locationInWindow: NSPoint) -> Bool {
    guard let frozen, !frozen.isHidden else { return false }
    return frozen.bounds.contains(frozen.convert(locationInWindow, from: nil))
  }

  @objc private func layoutChanged() {
    guard let table else { return }
    // Moving, hiding or resizing a column can expose other fields without
    // moving the clip view, even in a preview without saved preferences.
    table.needsLayout = true
    guard !applying else { return }
    if let pinned, table.sourceIndex(0) != pinned { setPin(nil) }
    updatePin()
    guard let key else { return }
    let columns = table.tableColumns
    let layout = TableColumnLayout(order: columns.compactMap { Int($0.identifier.rawValue) },
      widths: columns.map(\.width), hidden: columns.compactMap {
        $0.isHidden || $0 === revealed ? Int($0.identifier.rawValue) : nil
      },
      pinned: pinned)
    guard layout.valid(columns.count) else { return }
    write?.cancel()
    let task = DispatchWorkItem {
      if let data = try? JSONEncoder().encode(layout) { Preferences.storage.set(data, forKey: key) }
    }
    write = task
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: task)
  }
}

/// Mirror just the pinned cells intersecting the viewport. The underlying table
/// remains the only editable control, with one selection and one scroll position.
private final class PinnedColumn: NSView {
  private weak var table: PreviewTable?
  private let field: Int
  private var clipBounds = NSRect.zero
  override var isFlipped: Bool { true }
  init(table: PreviewTable, field: Int) {
    self.table = table
    self.field = field
    super.init(frame: .zero)
    if let scroll = table.enclosingScrollView {
      let clip = scroll.contentView
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
        name: NSView.boundsDidChangeNotification, object: clip)
      NotificationCenter.default.addObserver(self, selector: #selector(refresh),
        name: NSView.frameDidChangeNotification, object: clip)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(refresh),
      name: NSTableView.selectionDidChangeNotification, object: table)
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { fatalError() }

  @objc private func scrolled(_ note: Notification) {
    guard let clip = note.object as? NSClipView else { return }
    let bounds = clip.bounds
    if bounds.minY != clipBounds.minY || bounds.size != clipBounds.size || (bounds.minX > 0.5) != (clipBounds.minX > 0.5) {
      refresh()
    }
  }

  @objc func refresh() {
    guard let table, let scroll = table.enclosingScrollView else { isHidden = true; return }
    clipBounds = scroll.contentView.bounds
    guard table.waitingRows == nil, let column = table.tableColumns.first,
      table.sourceIndex(0) == field, clipBounds.minX > 0.5,
      let header = table.headerView, let host = superview, table.output?.gridEditing.pending != true
    else { isHidden = true; return }
    let area = scroll.contentView.frame.union(header.convert(header.visibleRect, to: host))
    frame = NSRect(x: scroll.contentView.frame.minX, y: area.minY,
      width: min(column.width, scroll.contentView.frame.width * 0.45), height: area.height)
    isHidden = false
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let table, let tab = table.output, let column = table.tableColumns.first else { return }
    Design.canvas.setFill()
    dirtyRect.fill()
    let clip = table.visibleRect
    let visible = table.rows(in: clip)
    if visible.location != NSNotFound {
      for r in visible.location..<NSMaxRange(visible) where tab.preview.rows.indices.contains(r) {
        let row = tab.preview.rows[r]
        guard row.indices.contains(field) else { continue }
        let y = table.convert(table.rect(ofRow: r), to: self).minY
        let rect = NSRect(x: 0, y: y, width: bounds.width, height: table.rowHeight)
        guard rect.intersects(dirtyRect) else { continue }
        (table.isRowSelected(r) ? Design.active : r % 2 == 1 ? Design.chrome : Design.canvas).setFill()
        rect.fill()
        let text = String(cellText(row[field]).prefix(160)) as NSString
        let font = TextRole.result.font
        text.draw(in: NSRect(x: 7, y: y + max(1, (table.rowHeight - font.pointSize - 3) / 2),
          width: max(0, rect.width - 12), height: table.rowHeight - 2),
          withAttributes: [.font: font, .foregroundColor: Design.text])
        Design.rule.setFill()
        NSRect(x: 0, y: rect.maxY, width: rect.width, height: 1).fill()
      }
    }
    if let header = table.headerView {
      let frame = header.convert(header.headerRect(ofColumn: 0), to: self)
      let rect = NSRect(x: 0, y: frame.minY, width: bounds.width, height: frame.height)
      Design.chrome.setFill()
      rect.fill()
      column.headerCell.draw(withFrame: rect, in: self)
    }
    Design.accent.withAlphaComponent(0.65).setFill()
    NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
  }
  override func scrollWheel(with event: NSEvent) { table?.scrollWheel(with: event) }
  override func mouseDown(with event: NSEvent) {
    guard let table else { return }
    table.scrollColumnToVisible(0)
    if let header = table.headerView, header.visibleRect.contains(header.convert(event.locationInWindow, from: nil)) {
      header.mouseDown(with: event)
    } else { table.mouseDown(with: event) }
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let table else { return nil }
    table.scrollColumnToVisible(0)
    if let header = table.headerView, header.visibleRect.contains(header.convert(event.locationInWindow, from: nil)) {
      return header.menu(for: event)
    }
    return table.menu(for: event)
  }
}

extension QueryPane {
  func resetPreviewColumns() { preview.table.layoutState.reset() }

  func addColumnLayoutActions(to menu: NSMenu, field: Int) {
    let table = preview.table
    let layout = table.layoutState
    let allow = !gridEditing.pending && !previewLoading
    menu.divide()
    let unpin = layout.pinned == field
    menu.entry(unpin ? "browse.unpin" : "browse.pin", "pin", allow) { [weak layout] in
      layout?.pin(unpin ? nil : field)
    }
    menu.entry("browse.hideColumn", "eye.slash", allow && table.visibleFields.count > 1) {
      [weak layout] in layout?.hide(field, true)
    }
    let hidden = table.tableColumns.filter(\.isHidden)
    if !hidden.isEmpty {
      let reveal = menu.group("browse.hidden")
      for c in hidden {
        guard let i = Int(c.identifier.rawValue) else { continue }
        let item = CommandItem(c.title) { [weak layout] in layout?.hide(i, false) }
        item.available = { allow }
        reveal.addItem(item)
      }
    }
    menu.entry("browse.resetColumns", "arrow.counterclockwise", allow) { [weak self] in
      self?.resetPreviewColumns()
    }
  }
}
