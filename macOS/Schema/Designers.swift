import AppKit

struct ColumnDraft: Equatable {
  var id = UUID()
  var name: String
  var type: String
  var primary = false, required = false, automatic = false, unique = false
  var value = ""
  var encoding = CharacterOptions()
  var comment = ""
  var unsigned = false
  var zerofill = false, binary = false, onUpdate = false
  var hasOptions: Bool { !encoding.inherit || !comment.isEmpty || unsigned || zerofill || binary || onUpdate }
  var blank: Bool {
    name.trimmingCharacters(in: .whitespaces).isEmpty && !primary && !automatic && !required
      && !unique && value.isEmpty && !hasOptions && type == "VARCHAR(255)"
  }
  static func characterType(_ spec: String) -> Bool {
    [.text, .choice, .set].contains(FieldIcon.type(spec))
  }
  static func numericType(_ spec: String) -> Bool {
    [.integer, .decimal].contains(FieldIcon.type(spec))
  }
  static let types = [
    "INTEGER", "BIGINT", "SMALLINT", "REAL", "DECIMAL(10,2)", "VARCHAR(64)", "VARCHAR(255)", "TEXT",
    "DATE", "DATETIME", "TIMESTAMP", "BLOB", "INT", "TINYINT", "MEDIUMINT", "DOUBLE", "FLOAT",
    "CHAR(1)", "BOOLEAN", "TIME", "JSON", "MEDIUMTEXT", "LONGTEXT", "VARBINARY(255)", "LONGBLOB",
    "TINYTEXT", "TINYBLOB", "MEDIUMBLOB",
    "YEAR", "BIT", "BINARY(16)", "CHAR(32)", "VARCHAR(128)", "VARCHAR(191)", "DECIMAL(20,6)",
  ]
  static func validType(_ type: String) -> Bool { FieldSpec.valid(type) }
  // 设计器预览使用 MySQL 默认转义。提交时服务在执行连接核实模式。
  static func literal(_ value: String, lite: Bool) throws -> String {
    guard !value.utf8.contains(0) else { throw PierError(L("column.escape")) }
    return FieldValue.quotedText(lite ? value : value.replacingOccurrences(of: "\\", with: "\\\\", options: .literal))
  }
  func definition(primaryIDs: Set<UUID>, lite: Bool, server: MySQLCatalog?, keys: TableKeys) throws -> String {
    let c = self
    let isPrimary = primaryIDs.contains(c.id)
    guard Self.validType(c.type) else { throw PierError(L("design.invalidType", ["name": c.name])) }
    if c.automatic
      && (!c.value.isEmpty || !isPrimary || primaryIDs.count != 1
        || !(lite
          ? ["INTEGER"] : FieldSpec.integers)
          .contains(lite ? c.type : FieldSpec(c.type).base))
    {
      throw PierError(L("design.autoHint"))
    }
    var line = SQL.ident(c.name) + " " + c.type
    if !lite {
      if c.unsigned || c.zerofill {
        guard Self.numericType(c.type) else {
          throw PierError(L("design.invalidType", ["name": c.name]))
        }
        line += c.zerofill ? " UNSIGNED ZEROFILL" : " UNSIGNED"
      }
      if c.binary {
        guard Self.characterType(c.type), c.encoding.collation.isEmpty else { throw PierError(L("inline.attributes")) }
        line += " BINARY"
      }
      if !c.encoding.inherit {
        guard Self.characterType(c.type) else { throw PierError(L("options.notText")) }
        line += " " + (try c.encoding.sql(using: server))
      }
    }
    if c.automatic && lite {
      line += " PRIMARY KEY AUTOINCREMENT"
    } else {
      if c.required || isPrimary { line += " NOT NULL" }
      if c.automatic { line += " AUTO_INCREMENT" }
    }
    if c.unique && !keys.isUnique(c.id) { line += " UNIQUE" }
    if !c.value.isEmpty {
      line += try FieldDefault(c.value, type: c.type, lite: lite).clause(required: isPrimary || c.required, lite: lite)
    }
    if !lite && c.onUpdate {
      guard let time = FieldSpec.clock(c.type) else { throw PierError(L("column.invalidDefault")) }
      line += " ON UPDATE " + time
    }
    if !lite && !c.comment.isEmpty {
      guard c.comment.unicodeScalars.count <= 1024 else {
        throw PierError(L("options.badColumnComment"))
      }
      line += " COMMENT " + (try Self.literal(c.comment, lite: false))
    }
    return line
  }

  static func create(
    database: String, name: String, columns: [ColumnDraft], lite: Bool,
    options: TableOptions = TableOptions(), server: MySQLCatalog? = nil,
    keys: TableKeys = TableKeys()
  ) throws
    -> String
  {
    let primary = columns.filter(\.primary)
    let primaryIDs = keys.primaryIDs(columns)
    guard StoredObject.valid(name), lite || (name.unicodeScalars.count <= 64 && !name.hasSuffix(" ")),
      !columns.isEmpty,
      Set(columns.map { $0.name.lowercased() }).count == columns.count,
      columns.allSatisfy({
        StoredObject.valid($0.name) && (lite || ($0.name.unicodeScalars.count <= 64 && !$0.name.hasSuffix(" ")))
      })
    else { throw PierError(L("design.names")) }
    var lines = [String]()
    for c in columns {
      lines.append(try c.definition(primaryIDs: primaryIDs, lite: lite, server: server, keys: keys))
    }
    if !primary.isEmpty && !(lite && primary.contains(where: \.automatic)) {
      lines.append("PRIMARY KEY (" + primary.map { SQL.ident($0.name) }.joined(separator: ", ") + ")")
    }
    if !lite && !options.nextID.isEmpty && !columns.contains(where: \.automatic) {
      throw PierError(L("options.notPrimary"))
    }
    if !keys.isEmpty {
      let target = TableShape(database: database, table: name, lite: lite, view: false)
      lines += try keys.inlineDeclarations(target, columns: columns)
    }
    let clauses = lite ? [] : try options.clauses(server: server)
    let suffix = clauses.isEmpty ? "" : "\n" + clauses.joined(separator: " ")
    return "CREATE TABLE " + SQL.qualified(database, name) + " (\n    "
      + lines.joined(separator: ",\n    ") + "\n)" + suffix + ";"
  }
}

final class DesignRows: NSView {
  override var isFlipped: Bool { true }
}
extension TableShape {
  func search(_ value: String, fields: [String]) -> String {
    let escaped = value.replacingOccurrences(of: "!", with: "!!").replacingOccurrences(
      of: "%", with: "!%"
    ).replacingOccurrences(of: "_", with: "!_")
    let pattern = SQL.literal("%" + escaped + "%", lite: lite)
    let tests = fields.map {
      "CAST(" + SQL.ident($0) + " AS " + (lite ? "TEXT" : "CHAR") + ") LIKE " + pattern
        + " ESCAPE '!'"
    }
    return "SELECT *\nFROM " + target + "\nWHERE " + tests.joined(separator: "\n   OR ")
      + "\nLIMIT 500;"
  }
}
private final class ComposerForm: Form {
  var resize: ((CGFloat, CGFloat) -> Void)?
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    resize?(newSize.width, newSize.height)
  }
}

final class QueryComposer: NSObject, NSSearchFieldDelegate {
  let list = DesignRows(), search = NSSearchField(), stats = label("", 11)
  lazy var allShown = Button(L("design.matchAll"), "checkmark.square") { [weak self] in
    self?.setShown(.on)
  }
  lazy var noneShown = Button(L("design.matchNone"), "square") { [weak self] in self?.setShown(.off)
  }
  let conditionRows = DesignRows()
  var removeButtons = [Button]()
  lazy var addConditionButton = Button(L("design.conditionAdd"), "plus.circle") { [weak self] in
    self?.addCondition()
  }
  private let surface = ComposerForm(594)
  var form: Form { surface }
  let limit = field("500"), order: NSPopUpButton, direction = popup(["ASC", "DESC"])
  var conditions = [(NSPopUpButton, NSPopUpButton, NSTextField)]()
  var columns = [NSButton]()
  let join = popup(["AND", "OR"])
  let baseFields: [String]
  private(set) var fields: [String]
  private(set) var links = [QueryPlan.Link]()
  let shape: TableShape
  init(_ shape: TableShape, fields: [String]) {
    self.fields = fields
    self.baseFields = fields
    self.shape = shape
    order = popup([L("design.noSort")] + fields)
    super.init()
    let toolbar = NSView()
    search.delegate = self
    search.placeholderString = L("index.find")
    search.box(2, 1, 175, 26)
    stats.box(188, 4, 150, 20)
    stats.textColor = Design.muted
    allShown.box(337, 0, 120, 28)
    noneShown.box(457, 0, 135, 28)
    toolbar.add(search, stats, allShown, noneShown)
    form.row("", toolbar)
    replaceLinks([])
    let pane = scrollPane(list, horizontal: false)
    pane.borderType = .bezelBorder
    form.row("", pane, height: 112)
    let controls = NSView()
    join.box(0, 0, 125, 28)
    addConditionButton.box(260, 0, 197, 28)
    controls.add(join, addConditionButton)
    form.row(L("design.join"), controls)
    let conditionPane = scrollPane(conditionRows, horizontal: false)
    conditionPane.borderType = .bezelBorder
    form.row("", conditionPane, height: 112)
    addCondition()
    addCondition()
    let line = NSView()
    order.box(0, 0, 289, 28)
    direction.box(294, 0, 167, 28)
    line.add(order, direction)
    form.row(L("design.sort"), line)
    form.row(L("design.limit"), limit)
    let base = form.frame.size
    let frames = form.subviews.map(\.frame)
    let first = pane.frame, second = conditionPane.frame
    allShown.autoresizingMask = .minXMargin
    noneShown.autoresizingMask = .minXMargin
    addConditionButton.autoresizingMask = .minXMargin
    direction.autoresizingMask = .minXMargin
    order.autoresizingMask = .width
    surface.resize = { [weak self, weak pane, weak conditionPane] width, height in
      guard let self, let pane, let conditionPane else { return }
      let dx = width - base.width, dy = max(0, height - base.height)
      for (view, original) in zip(self.form.subviews, frames) {
        var rect = original
        if !(view is NSTextField) || view === self.limit { rect.size.width += dx }
        if original.minY >= second.maxY { rect.origin.y += dy }
        else if original.minY >= first.maxY { rect.origin.y += floor(dy / 2) }
        if view === pane { rect.size.height += floor(dy / 2) }
        if view === conditionPane { rect.size.height += ceil(dy / 2) }
        view.frame = rect
      }
      self.filterColumns()
      self.updateRows()
    }
  }
  func replaceLinks(_ value: [QueryPlan.Link]) {
    links = value
    fields = QueryPlan(shape: shape, columns: baseFields, links: links).choices
    while columns.count > fields.count { columns.removeLast().removeFromSuperview() }
    for (i, name) in fields.enumerated() {
      if i >= columns.count {
        let b = NSButton(checkboxWithTitle: name, target: self, action: #selector(updateCount))
        b.cell?.lineBreakMode = .byTruncatingMiddle
        list.add(b)
        columns.append(b)
      }
      columns[i].title = name
      columns[i].toolTip = name
    }
    func update(_ menu: NSPopUpButton, empty: String) {
      let selection = menu.indexOfSelectedItem
      menu.removeAllItems()
      menu.addItems(withTitles: [empty] + fields)
      menu.selectItem(at: (0...fields.count).contains(selection) ? selection : 0)
    }
    update(order, empty: L("design.noSort"))
    for (column, _, _) in conditions { update(column, empty: L("design.none")) }
    filterColumns()
  }

  func controlTextDidChange(_ n: Notification) {
    guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
    filterColumns()
  }
  func setShown(_ state: NSControl.StateValue) {
    for b in columns where !b.isHidden { b.state = state }
    updateCount()
  }
  @objc func updateCount() {
    let selected = columns.filter { $0.state == .on }.count
    let shown = columns.filter { !$0.isHidden }.count
    stats.stringValue = L("design.matchTotal", ["shown": String(shown), "count": String(selected)])
    stats.toolTip = stats.stringValue
    allShown.isEnabled = shown > 0
    noneShown.isEnabled = shown > 0
  }
  func filterColumns() {
    let needle = search.stringValue
    let width = max(571, form.bounds.width - 23)
    let stride = floor((width - 7) / 3)
    var i = 0
    for b in columns {
      b.isHidden = !needle.isEmpty && !b.title.localizedCaseInsensitiveContains(needle)
      if b.isHidden { continue }
      b.box(7 + CGFloat(i % 3) * stride, 6 + CGFloat(i / 3) * 27, stride - 8, 23)
      i += 1
    }
    list.frame.size = NSSize(width: width, height: max(106, CGFloat((i + 2) / 3) * 27 + 8))
    list.scroll(.zero)
    updateCount()
  }
  func addCondition() {
    let column = popup([L("design.none")] + fields)
    let op = popup(QueryPlan.Predicate.operations)
    let input = field()
    op.target = self
    op.action = #selector(changeOperator(_:))
    let remove = Button("", "minus.circle", tip: L("design.conditionRemove")) {
      [weak self, weak column] in
      guard let self, let i = self.conditions.firstIndex(where: { $0.0 === column }) else { return }
      self.removeCondition(i)
    }
    conditions.append((column, op, input))
    removeButtons.append(remove)
    conditionRows.add(column, op, input, remove)
    updateRows()
    conditionRows.scrollToVisible(column.frame)
  }
  @objc func changeOperator(_ sender: NSPopUpButton) {
    guard let row = conditions.first(where: { $0.1 === sender }) else { return }
    row.2.isEnabled = sender.titleOfSelectedItem?.hasSuffix("NULL") != true
  }
  func removeCondition(_ i: Int) {
    let (col, op, val) = conditions.remove(at: i)
    col.removeFromSuperview()
    op.removeFromSuperview()
    val.removeFromSuperview()
    removeButtons.remove(at: i).removeFromSuperview()
    updateRows()
  }
  func updateRows() {
    let width = max(570, form.bounds.width - 24)
    conditionRows.frame.size = NSSize(
      width: width, height: max(108, CGFloat(conditions.count) * 35 + 6))
    for (i, (column, op, input)) in conditions.enumerated() {
      let y = CGFloat(i) * 35 + 5
      column.box(4, y, 196, 28)
      op.box(203, y, 121, 28)
      input.box(331, y, width - 372, 27)
      removeButtons[i].box(width - 36, y, 32, 27)
      column.setAccessibilityLabel(L("design.condition") + " " + String(i + 1))
      op.setAccessibilityLabel(L("ui.operator"))
      input.setAccessibilityLabel(L("ui.value"))
    }
  }
  var incompleteCondition: NSPopUpButton? {
    conditions.first { column, _, input in
      column.indexOfSelectedItem <= 0 && !input.stringValue.isEmpty
    }?.0
  }

  func sql(groups: [QueryPlan.Projection] = [], extra: [QueryPlan.Order] = []) throws -> String {
    guard incompleteCondition == nil else { throw PierError(L("tableFilter.needColumn")) }
    guard let n = Int(limit.stringValue) else { throw PierError(L("design.limitError")) }
    var plan = QueryPlan(shape: shape, columns: baseFields, links: links)
    plan.selected = columns.indices.filter { columns[$0].state == .on }
    plan.predicates = conditions.compactMap { column, operation, input -> QueryPlan.Predicate? in
      guard column.indexOfSelectedItem > 0, let symbol = operation.titleOfSelectedItem else { return nil }
      return .init(column: column.indexOfSelectedItem - 1, operation: symbol, value: input.stringValue)
    }
    plan.matchAny = join.indexOfSelectedItem == 1
    plan.groups = groups
    if order.indexOfSelectedItem > 0 {
      plan.orders.append(.init(column: order.indexOfSelectedItem - 1,
        descending: direction.indexOfSelectedItem == 1))
    }
    plan.orders += extra
    plan.limit = n
    return try plan.statement()
  }
}

extension Workspace {
  func designTable() {
    guard !profile.flag("readonly") else {
      notice(L("ui.read_only_profile"))
      return
    }
    guard !database.isEmpty else {
      notice(L("ui.choose_a_database"))
      return
    }
    guard let owner, let tab = current, owner.active === self,
      owner.permits("menu.designer"), window?.attachedSheet == nil else { return }
    if let existing = owner.toolsOpen.first(where: { $0.source === tab && $0.identifier?.rawValue == "createTable" }) {
      existing.displayTool()
      return
    }
    let designer = TableDesigner(database: database, lite: profile.lite)
    designer.destination = TableTarget(self)
    designer.panel.identifier = .init("createTable")
    designer.panel.title = L("tableChange.createTitle") + " · " + profile.str("name") + " / " + database
    designer.panel.workTitle = L("tableChange.createTitle") + " · " + database
    designer.panel.present(in: owner, for: tab, retaining: designer, page: .design,
                           cancel: { [weak designer] in designer?.dismiss() })
    designer.panel.focus(designer.tableName)
    if !profile.lite { designer.loadOptions(self) }
  }
  func composeQuery(search: Bool = false, filter: Bool = false) {
    guard let shape else {
      notice(L("ui.select_a_table_first"))
      return
    }
    guard let origin = current else { return }
    let anchor = selectedPage
    let source = shape.target
    hint.stringValue = L("structure.read", ["name": shape.table])
    metadata(columnSQL(shape.table)) { [weak self] rows in
      guard let self, self.owner?.active === self, self.current === origin,
        self.selectedPage === anchor, SQL.sameName(self.shape?.target, source) else { return }
      self.hint.stringValue = source
      let fields = rows.compactMap { $0.first as? String }
      guard !fields.isEmpty else {
        notice(L("structure.fail"))
        return
      }
      if search {
        guard let value = inputValue(L("menu.dataSearch"), detail: source + "\n" + L("design.literal"),
          placeholder: L("ui.value"), action: L("design.sql"), symbol: "magnifyingglass"),
          self.owner?.active === self, SQL.sameName(self.shape?.target, source)
        else { return }
        self.newTab(
          sql: shape.search(value, fields: fields), title: L("menu.dataSearch"),
          draft: true)
      } else {
        QueryBuilderPage(self, shape, fields: fields, filter: filter).present()
      }
    }
  }
}
