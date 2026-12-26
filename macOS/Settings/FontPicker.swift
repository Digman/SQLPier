import AppKit

private final class FontSampleCell: NSTableCellView {
  let name = label("", InterfaceType.body)
  let mark = NSImageView()
  var hasMarkColumn = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    mark.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
    mark.contentTintColor = Design.accent
    mark.setAccessibilityElement(false)
    textField = name
    add(mark, name)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let left: CGFloat = hasMarkColumn ? 22 : 0
    let height = min(bounds.height, ceil(name.intrinsicContentSize.height))
    name.box(left, bounds.midY - height / 2, bounds.width - left, height)
    mark.box(2, bounds.midY - 7, 14, 14)
  }
}

/// Keep names in a system font. Only visible rows construct a sample in their
/// actual typeface, including families with limited symbol coverage.
final class FontPicker: NSViewController, NSTableViewDelegate, NSTableViewDataSource,
  NSSearchFieldDelegate
{
  let role: TextRole
  let search = NSSearchField(), table = NSTableView()
  let empty = label(L("fonts.empty"), 12)
  private let onPick: (String) -> Void
  private(set) var matches = [String]()
  private let all: [String]
  weak var popover: NSPopover?

  init(_ role: TextRole, onPick: @escaping (String) -> Void) {
    self.role = role
    self.onPick = onPick
    let families = NSFontManager.shared.availableFontFamilies.filter {
      !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasPrefix("#")
    }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    let preferred = [
      "Menlo", "Monaco", "SF Mono", "JetBrains Mono", "Fira Code", "Source Code Pro", "Courier New",
      "PingFang SC", "Hiragino Sans GB",
    ]
    let top = preferred.filter { families.contains($0) }
    all = [""] + top + families.filter { !top.contains($0) }
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let root = Panel(Design.chrome)
    root.box(0, 0, 354, 339)
    view = root
    search.placeholderString = L("fonts.search")
    search.setAccessibilityLabel(L("fonts.search"))
    search.delegate = self
    search.box(12, 299, 330, 28)
    let box = scrollPane(table, horizontal: false)
    box.box(6, 8, 342, 282)
    box.drawsBackground = false
    table.backgroundColor = .clear
    table.rowHeight = 29
    table.headerView = nil
    table.selectionHighlightStyle = .regular
    table.allowsMultipleSelection = false
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    let family = NSTableColumn(identifier: .init("family"))
    family.width = 215
    table.addTableColumn(family)
    let sample = NSTableColumn(identifier: .init("sample"))
    sample.width = 98
    table.addTableColumn(sample)
    table.delegate = self
    table.dataSource = self
    table.target = self
    table.action = #selector(pickRow)
    table.setAccessibilityLabel(L(role.label))
    empty.textColor = Design.muted
    empty.alignment = .center
    empty.box(12, 238, 330, 22)
    root.add(search, box, empty)
    filter()
  }
  override func viewDidAppear() {
    super.viewDidAppear()
    view.window?.makeFirstResponder(search)
    if table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let id = column?.identifier, matches.indices.contains(row) else { return nil }
    let rowView =
      tableView.makeView(withIdentifier: id, owner: self) as? FontSampleCell ?? FontSampleCell(frame: .zero)
    rowView.identifier = id
    let cell = rowView.name
    let name = matches[row]
    let selected = name == role.style.family
    rowView.hasMarkColumn = id.rawValue == "family"
    rowView.mark.isHidden = !selected || !rowView.hasMarkColumn
    if rowView.hasMarkColumn {
      cell.stringValue = name.isEmpty ? role.system : name
      cell.font = .systemFont(ofSize: 12.5, weight: selected ? .semibold : .regular)
      cell.setAccessibilityLabel(selected ? L("fonts.current", ["font": cell.stringValue]) : cell.stringValue)
      cell.toolTip = cell.stringValue
    } else {
      cell.stringValue = "Aa 09 中文"
      cell.alignment = .center
      cell.font = role.makeFont(name, 13)
    }
    rowView.needsLayout = true
    return rowView
  }
  func filter() {
    let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    matches =
      query.isEmpty
      ? all
      : all.filter {
        ($0.isEmpty ? role.system : $0).localizedCaseInsensitiveContains(query)
      }
    empty.isHidden = !matches.isEmpty
    table.reloadData()
    if !matches.isEmpty {
      let row = query.isEmpty ? matches.firstIndex(of: role.style.family) ?? 0 : 0
      table.selectRowIndexes([row], byExtendingSelection: false)
      table.scrollRowToVisible(row)
    }
  }
  func controlTextDidChange(_ obj: Notification) {
    if (search.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
    filter()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy action: Selector) -> Bool {
    guard !textView.hasMarkedText() else { return false }
    switch action {
    case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
      guard !matches.isEmpty else { return true }
      let step = action == #selector(NSResponder.moveDown(_:)) ? 1 : -1
      let row = max(0, min(matches.count - 1, table.selectedRow + step))
      table.selectRowIndexes([row], byExtendingSelection: false)
      table.scrollRowToVisible(row)
    case #selector(NSResponder.insertNewline(_:)): accept()
    case #selector(NSResponder.cancelOperation(_:)): popover?.performClose(nil)
    default: return false
    }
    return true
  }
  @objc func pickRow() {
    guard table.clickedRow >= 0 else { return }
    accept()
  }
  @objc func accept() {
    let row = table.selectedRow
    guard matches.indices.contains(row) else { return }
    let family = matches[row]
    popover?.performClose(nil)
    onPick(family)
  }
}

final class FontControl: NSControl {
  let role: TextRole
  let family = NSButton(), points = NSPopUpButton()
  var changed: (() -> Void)?
  private(set) var picker: NSPopover?

  init(_ role: TextRole) {
    self.role = role
    super.init(frame: .zero)
    family.bezelStyle = .rounded
    family.setButtonType(.momentaryPushIn)
    family.alignment = .left
    family.image = NSImage(
      systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
    family.imagePosition = .imageTrailing
    family.imageScaling = .scaleProportionallyDown
    family.cell?.lineBreakMode = .byTruncatingTail
    family.font = .systemFont(ofSize: 12.5)
    family.target = self
    family.action = #selector(showFonts)
    family.setAccessibilityLabel(L(role.label))
    points.font = .systemFont(ofSize: 12.5)
    points.addItems(withTitles: role.sizes.map { "\($0) pt" })
    points.setAccessibilityLabel(L(role.label) + " · " + L("settings.font"))
    points.target = self
    points.action = #selector(resizeFont)
    add(family, points)
    synchronize()
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let width = max(82, ceil(points.intrinsicContentSize.width))
    let height = min(bounds.height, ceil(family.intrinsicContentSize.height))
    let pointHeight = min(bounds.height, ceil(points.intrinsicContentSize.height))
    family.box(0, bounds.midY - height / 2, bounds.width - width - SettingLayout.gap, height)
    points.box(bounds.width - width, bounds.midY - pointHeight / 2, width, pointHeight)
  }

  func synchronize() {
    let style = role.style
    family.title = style.family.isEmpty ? role.system : style.family
    family.toolTip = family.title
    family.setAccessibilityValue(family.title)
    points.selectItem(at: style.size - role.sizes.lowerBound)
  }
  @objc func showFonts() {
    if let picker, picker.isShown {
      picker.performClose(nil)
      return
    }
    let panel = NSPopover()
    panel.behavior = .transient
    let ui = makePicker()
    ui.popover = panel
    panel.contentViewController = ui
    picker = panel
    panel.show(relativeTo: family.bounds, of: family, preferredEdge: .minY)
  }
  func makePicker() -> FontPicker {
    FontPicker(role) { [weak self] name in
      guard let self else { return }
      self.apply(name, self.role.style.size)
    }
  }
  @objc func resizeFont() {
    apply(role.style.family, role.sizes.lowerBound + points.indexOfSelectedItem)
  }
  private func apply(_ name: String, _ size: Int) {
    Preferences.changeFont(role, family: name, size: size)
    synchronize()
    changed?()
  }
}
