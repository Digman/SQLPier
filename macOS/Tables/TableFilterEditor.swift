import AppKit

/// Draft conditions stay local until Apply. The popover can be dismissed without a read.
final class TableFilterEditor: NSViewController {
  final class Line: NSView {
    let column = NSComboBox()
    let comparison = popup(RowCondition.allCases.map { L($0.rawValue) })
    let value = field("", L("ui.value"))
    private let original: TableFilter.Rule?
    let remove = Button("", "minus.circle", tip: L("design.conditionRemove")) {}
    var condition: RowCondition { RowCondition.allCases[comparison.indexOfSelectedItem] }

    init(_ columns: [String], _ rule: TableFilter.Rule?) {
      original = rule
      super.init(frame: .zero)
      column.addItems(withObjectValues: columns)
      column.numberOfVisibleItems = 10
      column.completes = true
      column.placeholderString = L("tableFilter.column")
      column.setAccessibilityLabel(L("tableFilter.column"))
      column.stringValue = rule?.column ?? ""
      value.stringValue = rule?.value ?? ""
      comparison.setAccessibilityLabel(L("tableFilter.operator"))
      comparison.selectItem(
        at: RowCondition.allCases.firstIndex(of: rule?.condition ?? .equal) ?? 0)
      comparison.target = self
      comparison.action = #selector(update)
      remove.iconSize = 14
      for input: NSControl in [column, comparison, value] {
        input.font = .systemFont(ofSize: 12)
      }
      add(column, comparison, value, remove)
      update()
    }
    required init?(coder: NSCoder) { fatalError() }
    var rule: TableFilter.Rule {
      let name = column.stringValue, text = value.stringValue
      if let original, SQL.sameName(original.column, name), original.value.utf8.elementsEqual(text.utf8) {
        return .init(name, condition, operand: original.operand)
      }
      return .init(name, condition, text)
    }
    override func layout() {
      super.layout()
      column.box(2, 5, 166, 25)
      comparison.box(175, 5, 163, 25)
      value.box(346, 5, bounds.width - 379, 25)
      remove.box(bounds.width - 29, 3, 28, 28)
    }
    @objc func update() {
      value.isEnabled = condition.usesValue
      value.isHidden = !value.isEnabled
    }
  }

  private let columns: [String]
  private let initial: TableFilter
  private let lite: Bool
  private let finish: (TableFilter?) -> Void
  private let rows = DesignRows()
  private lazy var list = scrollPane(rows, horizontal: false)
  private let hint = label(L("tableFilter.hint"), 11)
  private let heading = label(L("tableFilter.title"), InterfaceType.panelTitle, .semibold)
  private let line = Panel(Design.rule)
  private let add = Button(L("tableFilter.add"), "plus", tip: L("tableFilter.add")) {}
  private let reset = Button(L("grid.clearAll"), "", tip: L("grid.clearAll")) {}
  private let cancel = NSButton(title: L("ui.cancel"), target: nil, action: nil)
  let applyButton = Button(L("tableFilter.apply"), "", tip: L("tableFilter.apply")) {}
  let text = NSSearchField()
  let join = NSSegmentedControl(
    labels: [L("tableFilter.all"), L("tableFilter.any")],
    trackingMode: .selectOne, target: nil, action: nil)
  private(set) var lines = [Line]()

  init(
    columns: [String], filter: TableFilter, text: String, lite: Bool,
    finish: @escaping (TableFilter?) -> Void
  ) {
    self.columns = columns
    self.initial = filter
    self.lite = lite
    self.finish = finish
    super.init(nibName: nil, bundle: nil)
    self.text.stringValue = text
  }
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    view = Panel(Design.chrome)
    heading.textColor = Design.text
    text.placeholderString = L("tableFilter.allColumns")
    text.setAccessibilityLabel(text.placeholderString)
    text.sendsWholeSearchString = true
    join.selectedSegment = initial.matchAny ? 1 : 0
    join.controlSize = .small
    join.setAccessibilityLabel(L("tableFilter.conditions"))
    hint.textColor = Design.muted
    hint.maximumNumberOfLines = 2
    hint.lineBreakMode = .byWordWrapping
    list.drawsBackground = false
    list.borderType = .noBorder
    add.block = { [weak self] in self?.addLine() }
    reset.isEnabled = !initial.isEmpty
    reset.block = { [weak self] in self?.finish(TableFilter.none) }
    cancel.target = self
    cancel.action = #selector(cancelFilter)
    cancel.useLocalKey("\u{1B}")
    applyButton.style = .primary
    applyButton.useLocalKey("\r")
    applyButton.block = { [weak self] in self?.submit() }
    view.add(heading, join, text, list, add, hint, line, reset, cancel, applyButton)
    for rule in initial.rules { append(rule) }
    if lines.isEmpty { append(nil) }
    resize()
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    view.window?.makeFirstResponder(lines.first?.column ?? text)
  }

  private func append(_ rule: TableFilter.Rule?) {
    let row = Line(columns, rule)
    row.remove.block = { [weak self, weak row] in
      guard let self, let row else { return }
      row.removeFromSuperview()
      self.lines.removeAll { $0 === row }
      self.resize()
    }
    rows.addSubview(row)
    lines.append(row)
  }

  func addLine() {
    append(nil)
    resize()
    if let last = lines.last {
      rows.scrollToVisible(last.frame)
      view.window?.makeFirstResponder(last.column)
    }
  }

  private func resize() {
    let height = CGFloat(min(5, max(1, lines.count))) * 35
    let h = 203 + height
    view.setFrameSize(NSSize(width: 568, height: h))
    preferredContentSize = view.frame.size
    heading.box(18, h - 37, 234, 22)
    join.box(323, h - 39, 227, 26)
    join.segmentDistribution = .fillEqually
    join.isEnabled = lines.count > 1
    text.box(18, h - 75, 532, 26)
    list.box(16, 116, 536, height)
    let width = list.contentSize.width
    rows.box(0, 0, width, CGFloat(lines.count) * 35)
    for (index, row) in lines.enumerated() {
      row.box(0, CGFloat(index) * 35, width, 35)
    }
    add.box(10, 72, 144, 30)
    add.alignsLeading = true
    hint.box(154, 66, 396, 38)
    line.box(0, 57, 568, 1)
    reset.alignsLeading = true
    let actions = DialogActions(width: view.bounds.width, centerY: 28)
    actions.leading([(reset, 143)])
    actions.trailing([(cancel, 99), (applyButton, 103)])
  }

  @objc private func cancelFilter() { finish(nil) }

  func showError(_ message: String) {
    hint.stringValue = message
    hint.toolTip = message
    hint.textColor = .systemRed
  }

  private func submit() {
    var rules = [TableFilter.Rule]()
    for row in lines {
      let name = row.column.stringValue
      if name.isEmpty && row.value.stringValue.isEmpty && row.condition == .equal { continue }
      guard columns.contains(where: { SQL.sameName($0, name) }) else {
        showError(L("tableFilter.needColumn"))
        rows.scrollToVisible(row.frame)
        view.window?.makeFirstResponder(row.column)
        return
      }
      rules.append(row.rule)
    }
    do {
      let filter = try TableFilter.make(
        text: text.stringValue, rules: rules,
        matchAny: join.selectedSegment == 1, columns: columns, lite: lite)
      finish(filter)
    } catch {
      showError(error.localizedDescription)
    }
  }
}
