import AppKit

/// The plan and form stay alive when its SQL is opened in a query tab.
final class QueryBuilderPage: NSObject {
  private let destination: TableTarget
  private weak var panel: ToolPanel?
  let composer: QueryComposer
  let root = Panel(Design.canvas)
  let sections = NSSegmentedControl(
    labels: [L("builder.fields"), "JOIN", L("builder.groups"), L("index.preview")],
    trackingMode: .selectOne, target: nil, action: nil)
  private let title = label("", InterfaceType.body, .semibold), status = label("", InterfaceType.caption)
  private let sql = Editor()
  private lazy var sqlBox = scrollPane(sql, horizontal: false)
  private let joins = Panel(Design.canvas), grouping = Panel(Design.canvas)
  let candidate: SchemaNamePicker
  private let joinKind = popup(QueryPlan.Join.allCases.map(\.rawValue))
  private let left = popup([]), right = popup([])
  private let equals = label("=", InterfaceType.body, .semibold)
  private let spinner = NSProgressIndicator()
  private let joinHint = label("", InterfaceType.caption)
  private let sources = NSTextView()
  private lazy var trail = scrollPane(sources, horizontal: false)
  private var pending = 0
  private var available = [String](), candidateName = ""
  private let groupRows = DesignRows()
  private lazy var rows = scrollPane(groupRows, horizontal: false)
  private var aggregates = [GroupRow]()
  private let groupHint = label(L("builder.groupHint"), InterfaceType.caption)
  private let extraSort = popup([]), extraDirection = popup(["ASC", "DESC"])
  private let sortLabel = label(L("builder.extraSort"), InterfaceType.caption, .medium)
  private let subtitle: String
  private lazy var addJoin = Button(L("builder.addJoin"), "plus") { [weak self] in self?.appendLink() }
  private lazy var removeJoin = Button(L("builder.undoJoin"), "arrow.uturn.backward") {
    [weak self] in self?.removeLink()
  }
  private lazy var addGroup = Button(L("builder.addGroup"), "plus") { [weak self] in
    self?.appendGroup()
  }
  private lazy var addCount = Button("COUNT(*)", "plus") { [weak self] in self?.appendGroup(count: true) }
  private lazy var open = NSButton(title: L("design.sql"), target: self, action: #selector(openSQL))
  private lazy var copy = Button(L("ctx.copySQL"), "doc.on.doc") { [weak self] in
    self?.generate { clipboard($0) }
  }
  private lazy var done = NSButton(title: L("ui.close"), target: self, action: #selector(dismiss))

  init(_ workspace: Workspace, _ shape: TableShape, fields: [String], filter: Bool) {
    destination = TableTarget(workspace)
    composer = QueryComposer(shape, fields: fields)
    subtitle = filter ? L("ui.filter_rows") : L("menu.builder")
    let names = workspace.nodes.prefix(2).flatMap { section in
      section.children.compactMap { ["table", "view"].contains($0.kind) ? $0.title : nil }
    }
    candidate = SchemaNamePicker(L("diff.name"), names: names)
    super.init()
    if filter { composer.limit.stringValue = "1000" }
    root.setFrameSize(NSSize(width: 820, height: 560))
    title.stringValue = shape.target
    title.toolTip = title.stringValue
    title.lineBreakMode = .byTruncatingMiddle
    sections.selectedSegment = 0
    sections.target = self
    sections.action = #selector(switchPage)
    sections.segmentStyle = .rounded
    sections.font = InterfaceType.actionFont
    sections.setAccessibilityLabel(subtitle)
    for text in [sql as NSTextView, sources] {
      text.isEditable = false
      text.isRichText = false
      text.isSelectable = true
      text.font = TextRole.sql.font
      text.autoresizingMask = [.width]
      text.textContainerInset = NSSize(width: 12, height: 11)
      text.textContainer?.widthTracksTextView = true
      text.backgroundColor = Design.surface
      text.textColor = Design.text
    }
    sql.textContainerInset.width = Design.size("editor", "gutter", 54)
    sql.setAccessibilityLabel(L("index.preview"))
    sources.setAccessibilityLabel("JOIN")
    sources.textColor = Design.keyword
    status.lineBreakMode = .byTruncatingTail
    joinHint.stringValue = L("builder.match")
    for text in [status, joinHint, groupHint] {
      text.textColor = Design.muted
      text.toolTip = text.stringValue
      text.lineBreakMode = .byTruncatingTail
    }
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    left.setAccessibilityLabel(L("builder.leftKey"))
    right.setAccessibilityLabel(L("builder.rightKey"))
    candidate.select = { [weak self] name in self?.selectCandidate(name) }
    candidate.changed = { [weak self] in
      guard let self else { return }
      if !SQL.sameName(candidateName, candidate.control.stringValue) {
        pending += 1
        spinner.stopAnimation(nil)
      }
      validateJoin()
    }
    joins.add(candidate.control, joinKind, spinner, addJoin, removeJoin, left, equals, right, joinHint, trail)
    rows.borderType = .bezelBorder
    grouping.add(groupHint, addGroup, addCount, rows, sortLabel, extraSort, extraDirection)
    extraSort.setAccessibilityLabel(L("builder.extraSort"))
    open.bezelStyle = .rounded
    open.bezelColor = Design.primary
    root.add(title, sections, composer.form, joins, grouping, sqlBox, status, copy, done, open)
    root.onResize = { [weak self] in self?.layout() }
    updateFields()
    switchPage()
  }

  func present() {
    guard let ws = destination.workspace, destination.tab === ws.current,
      let page = ws.openPage(.builder, title: subtitle + " · " + composer.shape.table,
                             content: root, retaining: self) else { return }
    panel = page
    page.preferredSave = open
    let initial = closeInputs
    page.closeForm = { [weak self] in
      guard let inputs = self?.closeInputs, inputs != initial else { return .clean }
      return .form(inputs)
    }
    page.draftSQL = { [weak self] in (try? self?.statement()) ?? "" }
    page.unfinishedDraft = { [weak self] in
      guard let self else { return false }
      return (try? self.statement()) == nil
    }
    page.focus(composer.search)
  }

  private func layout() {
    let w = root.bounds.width, h = root.bounds.height
    let bar = min(w - 190, sections.intrinsicContentSize.width + 8)
    sections.box(w - bar - 16, h - 39, bar, 28)
    title.box(18, h - 34, w - bar - 56, 21)
    for area: NSView in [composer.form, joins, grouping, sqlBox] where !area.isHidden {
      area.box(16, 54, w - 32, max(1, h - 104))
    }
    let edge = DialogActions(width: w, centerY: 26).trailing([(copy, 114), (done, 90), (open, 156)])
    status.box(17, 16, max(0, edge - 35), 20)
    let width = w - 32
    switch sections.selectedSegment {
    case 1:
      let height = joins.bounds.height
      joinKind.box(0, height - 32, 145, 28)
      candidate.control.box(157, height - 30, width - 472, 26)
      spinner.box(width - 308, height - 25, 16, 16)
      addJoin.box(width - 283, height - 33, 122, 30)
      removeJoin.box(width - 151, height - 33, 151, 30)
      let key = floor((width - 39) / 2)
      left.box(0, height - 75, key, 29)
      equals.box(key + 14, height - 70, 20, 20)
      right.box(key + 38, height - 75, key, 29)
      joinHint.box(3, height - 105, width - 6, 20)
      trail.box(0, 0, width, max(1, height - 116))
      sources.frame.size.width = trail.contentSize.width
    case 2:
      let height = grouping.bounds.height
      addGroup.box(0, height - 32, 147, 28)
      addCount.box(162, height - 32, 125, 28)
      groupHint.box(300, height - 29, width - 308, 23)
      rows.box(0, 50, width, max(1, height - 97))
      sortLabel.box(3, 10, 130, 22)
      extraSort.box(137, 7, width - 268, 29)
      extraDirection.box(width - 120, 7, 118, 29)
      layoutRows()
    case 3: sql.frame.size.width = sqlBox.contentSize.width
    default: break
    }
  }

  @objc func switchPage() {
    let page = sections.selectedSegment
    for (index, area) in ([composer.form, joins, grouping, sqlBox] as [NSView]).enumerated() {
      area.isHidden = page != index
    }
    setStatus(page == 1 ? L("builder.joinGuide") : L("design.choices"))
    layout()
    if page == 3 {
      sql.string = ""
      generate { statement in
        sql.string = statement
        sql.highlight()
        sql.scrollToBeginningOfDocument(nil)
      }
    }
    if page == 0 { panel?.focus(composer.search) }
    if page == 1 { panel?.focus(candidate.control) }
  }

  private func setStatus(_ message: String, error: Bool = false) {
    status.stringValue = message
    status.textColor = error ? .systemRed : Design.muted
    status.toolTip = message
  }

  func selectCandidate(_ name: String) {
    guard let ws = destination.workspace, let tab = destination.tab,
      ws.current === tab, SQL.sameName(ws.database, destination.database), StoredObject.valid(name)
    else { return }
    pending += 1
    let ticket = pending
    candidateName = name
    available = []
    right.removeAllItems()
    validateJoin()
    spinner.startAnimation(nil)
    ws.readSchema(ws.columnSQL(name), from: destination) { [weak self] result in
      guard let self, self.pending == ticket else { return }
      self.spinner.stopAnimation(nil)
      guard SQL.sameName(name, self.candidate.control.stringValue) else { return }
      do {
        guard let reply = try result.get() as? Object, !reply.flag("truncated"), reply.str("error").isEmpty
        else { throw PierError(L("structure.fail")) }
        let columns = reply.rows.compactMap { $0.first as? String }
        guard !columns.isEmpty else { throw PierError(L("structure.fail")) }
        self.available = columns
        self.right.addItems(withTitles: columns)
        self.right.selectItem(at: 0)
        self.validateJoin()
        self.setStatus(L("builder.joinGuide"))
      } catch {
        self.candidate.allowResubmission()
        self.setStatus(error.localizedDescription, error: true)
      }
    }
  }

  private func validateJoin() {
    addJoin.isEnabled = !available.isEmpty && SQL.sameName(candidateName, candidate.control.stringValue)
    right.isEnabled = addJoin.isEnabled
  }

  func appendLink() {
    let source = left.indexOfSelectedItem, target = right.indexOfSelectedItem
    guard addJoin.isEnabled, SQL.sameName(candidateName, candidate.control.stringValue),
      composer.fields.indices.contains(source), available.indices.contains(target),
      let kind = QueryPlan.Join(rawValue: joinKind.titleOfSelectedItem ?? "") else { return }
    let link = QueryPlan.Link(table: candidateName, columns: available, kind: kind,
                              source: source, destination: target)
    composer.replaceLinks(composer.links + [link])
    updateFields()
  }

  func removeLink() {
    guard let link = composer.links.last else { return }
    let start = composer.fields.count - link.columns.count
    let conditions = composer.conditions.indices.filter { composer.conditions[$0].0.indexOfSelectedItem > start }
    let selected = composer.columns.dropFirst(start).contains { $0.state == .on }
    let grouped = aggregates.contains { $0.field.indexOfSelectedItem > start }
    if !conditions.isEmpty || selected || grouped || composer.order.indexOfSelectedItem > start
      || extraSort.indexOfSelectedItem > start {
      guard alert(L("builder.removeDependent"), confirm: L("field.remove")) else { return }
    }
    for index in conditions.reversed() { composer.removeCondition(index) }
    composer.replaceLinks(Array(composer.links.dropLast()))
    for row in aggregates where row.field.indexOfSelectedItem > start { row.removeFromSuperview() }
    aggregates.removeAll { $0.field.indexOfSelectedItem > start }
    updateFields()
  }

  private func updateFields() {
    let fields = composer.fields
    left.removeAllItems()
    left.addItems(withTitles: fields)
    left.selectItem(at: 0)
    let index = extraSort.indexOfSelectedItem
    extraSort.removeAllItems()
    extraSort.addItems(withTitles: [L("design.noSort")] + fields)
    extraSort.selectItem(at: (0...fields.count).contains(index) ? index : 0)
    for row in aggregates { row.updateFields(fields) }
    removeJoin.isEnabled = !composer.links.isEmpty
    validateJoin()
    var text = "FROM " + composer.shape.target + " AS t1"
    for (i, link) in composer.links.enumerated() {
      let table = SQL.qualified(composer.shape.database, link.table)
      text += "\n\(link.kind.rawValue) \(table) AS t\(i + 2)"
      text += "\n    ON \(fields[link.source]) = t\(i + 2).\(link.columns[link.destination])"
    }
    sources.string = text
    updateGrouping()
  }

  func appendGroup(count: Bool = false) {
    let row = GroupRow(fields: composer.fields, count: count)
    row.remove = { [weak self, weak row] in
      guard let self, let row else { return }
      row.removeFromSuperview()
      self.aggregates.removeAll { $0 === row }
      self.updateGrouping()
    }
    aggregates.append(row)
    groupRows.add(row)
    updateGrouping()
    groupRows.scrollToVisible(row.frame)
  }

  private func updateGrouping() {
    let ordinary = aggregates.isEmpty
    for control: NSControl in [extraSort, extraDirection, composer.order, composer.direction] {
      control.isEnabled = ordinary
    }
    for check in composer.columns { check.isEnabled = ordinary }
    layoutRows()
  }

  private func layoutRows() {
    let width = max(662, rows.contentSize.width)
    groupRows.frame.size = NSSize(width: width, height: max(1, CGFloat(aggregates.count) * 45 + 8))
    for (index, row) in aggregates.enumerated() {
      row.box(5, 5 + CGFloat(index) * 45, width - 10, 40)
      row.layoutFields()
    }
  }

  // 无效条件和未加入的 JOIN 不一定出现在 SQL 预览中，也属于用户输入。
  private var closeInputs: [String] {
    let choices = [composer.order, composer.direction, composer.join, extraSort, extraDirection,
                   joinKind, left, right].map { String($0.indexOfSelectedItem) }
    var inputs = [composer.limit.stringValue, candidate.control.stringValue, sources.string] + choices
    inputs.append(composer.columns.map { $0.state == .on ? "1" : "0" }.joined())
    for (column, operation, value) in composer.conditions {
      inputs += [String(column.indexOfSelectedItem), String(operation.indexOfSelectedItem), value.stringValue]
    }
    for row in aggregates { inputs += row.closeInputs }
    return inputs
  }

  func statement() throws -> String {
    var order = [QueryPlan.Order]()
    if extraSort.indexOfSelectedItem > 0 {
      order.append(.init(column: extraSort.indexOfSelectedItem - 1,
                         descending: extraDirection.indexOfSelectedItem == 1))
    }
    return try composer.sql(groups: aggregates.map { $0.projection }, extra: order)
  }

  private func generate(_ use: (String) -> Void) {
    do { use(try statement()) }
    catch {
      if let column = composer.incompleteCondition {
        if sections.selectedSegment != 0 {
          sections.selectedSegment = 0
          switchPage()
        }
        column.scrollToVisible(column.bounds)
        panel?.focus(column)
      }
      setStatus(error.localizedDescription, error: true)
    }
  }

  @objc private func openSQL() {
    guard let ws = destination.workspace, let tab = destination.tab, ws.current === tab,
      ws.owner?.active === ws, panel?.source === tab, !tab.closedSession,
      SQL.sameName(ws.database, destination.database), SQL.sameName(tab.dbName, destination.database)
    else { setStatus(L("structure.changed"), error: true); return }
    generate { ws.newTab(sql: $0, title: composer.shape.table, draft: true) }
  }

  @objc private func dismiss() { panel?.finishTool() }
}

private final class GroupRow: NSView {
  private let function = popup(QueryPlan.Function.allCases.map(\.rawValue))
  let field = popup([])
  private let alias = NSTextField()
  private let operation = popup(["HAVING"] + Array(QueryPlan.Predicate.operations.prefix(6)))
  private let threshold = NSTextField()
  private let direction = popup([L("design.noSort"), "ASC", "DESC"])
  var remove: (() -> Void)?
  private lazy var delete = Button("", "minus.circle", tip: L("design.conditionRemove")) {
    [weak self] in self?.remove?()
  }

  init(fields: [String], count: Bool) {
    super.init(frame: .zero)
    alias.placeholderString = L("builder.alias")
    alias.setAccessibilityLabel(L("builder.alias"))
    threshold.placeholderString = L("ui.value")
    threshold.setAccessibilityLabel("HAVING")
    operation.setAccessibilityLabel("HAVING")
    direction.setAccessibilityLabel(L("design.sort"))
    field.setAccessibilityLabel(L("ui.columns"))
    function.selectItem(at: count ? 1 : 0)
    function.target = self
    function.action = #selector(change)
    operation.target = self
    operation.action = #selector(change)
    updateFields(fields)
    field.selectItem(at: count || fields.isEmpty ? 0 : 1)
    add(function, field, alias, operation, threshold, direction, delete)
    change()
  }
  required init?(coder: NSCoder) { fatalError() }
  func updateFields(_ fields: [String]) {
    let index = field.indexOfSelectedItem
    field.removeAllItems()
    field.addItems(withTitles: ["*"] + fields)
    field.selectItem(at: (0...fields.count).contains(index) ? index : 0)
  }
  @objc private func change() {
    operation.isEnabled = function.indexOfSelectedItem > 0
    threshold.isEnabled = operation.isEnabled && operation.indexOfSelectedItem > 0
    if function.indexOfSelectedItem != 1 && field.indexOfSelectedItem == 0 && field.numberOfItems > 1 {
      field.selectItem(at: 1)
    }
    field.item(at: 0)?.isEnabled = function.indexOfSelectedItem == 1
  }
  func layoutFields() {
    let width = bounds.width
    let free = max(192, width - 458)
    let column = (free * 0.57).rounded()
    function.box(0, 6, 113, 28)
    field.box(119, 6, column, 28)
    alias.box(125 + column, 8, free - column, 24)
    operation.box(132 + free, 6, 105, 28)
    threshold.box(243 + free, 8, 67, 24)
    direction.box(317 + free, 6, 103, 28)
    delete.box(width - 30, 6, 28, 28)
  }
  var closeInputs: [String] {
    [alias.stringValue, threshold.stringValue]
      + [function, field, operation, direction].map { String($0.indexOfSelectedItem) }
  }

  var projection: QueryPlan.Projection {
    let kind = QueryPlan.Function(rawValue: function.titleOfSelectedItem ?? "") ?? .key
    let index = field.indexOfSelectedItem
    var result = QueryPlan.Projection(function: kind, column: index > 0 ? index - 1 : nil,
                                      alias: alias.stringValue)
    if kind != .key, operation.indexOfSelectedItem > 0 {
      result.having = operation.titleOfSelectedItem
      result.threshold = threshold.stringValue
    }
    if direction.indexOfSelectedItem > 0 { result.descending = direction.indexOfSelectedItem == 2 }
    return result
  }
}
