import AppKit

struct ColumnDraft {
  var name: String
  var type: String
  var primary = false, required = false, automatic = false, unique = false
  var value = ""
  var encoding = CharacterOptions()
  var comment = ""
  var unsigned = false
  var hasOptions: Bool { !encoding.inherit || !comment.isEmpty || unsigned }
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
  static func validType(_ type: String) -> Bool {
    if types.contains(type) { return true }
    if type.range(
      of: #"^(VARBINARY|VARCHAR|BINARY|CHAR)\([1-9][0-9]{0,4}\)$"#, options: .regularExpression)
      != nil
    {
      return true
    }
    if type.range(of: #"^DECIMAL\([1-9][0-9]?(,[0-9]{1,2})?\)$"#, options: .regularExpression)
      != nil
    {
      let parts = type.dropFirst(8).dropLast().split(separator: ",").compactMap { Int($0) }
      guard let precision = parts.first, precision <= 65 else { return false }
      return parts.count == 1 || parts[1] <= min(30, precision)
    }
    return false
  }
  // MySQL DDL requires a literal here. Do not emit a CONVERT expression or
  // guess whether the remote session uses NO_BACKSLASH_ESCAPES.
  static func literal(_ value: String, lite: Bool) throws -> String {
    guard !value.utf8.contains(0), lite || !value.utf8.contains(92) else {
      throw PierError(L("column.escape"))
    }
    return SQL.literal(value, lite: lite)
  }
  static func create(
    database: String, name: String, columns: [ColumnDraft], lite: Bool,
    options: TableOptions = TableOptions(), server: MySQLCatalog? = nil
  ) throws
    -> String
  {
    let keys = columns.filter(\.primary)
    guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.contains("\0"),
      !columns.isEmpty,
      Set(columns.map { $0.name.lowercased() }).count == columns.count,
      columns.allSatisfy({
        !$0.name.trimmingCharacters(in: .whitespaces).isEmpty && !$0.name.contains("\0")
      })
    else { throw PierError(L("design.names")) }
    var lines = [String]()
    for c in columns {
      guard validType(c.type) else { throw PierError(L("design.invalidType", ["name": c.name])) }
      if c.automatic
        && (!c.value.isEmpty || !c.primary || keys.count != 1
          || !(lite
            ? ["INTEGER"] : ["INTEGER", "BIGINT", "SMALLINT", "INT", "MEDIUMINT", "TINYINT"])
            .contains(c.type))
      {
        throw PierError(L("design.autoHint"))
      }
      var line = SQL.ident(c.name) + " " + c.type
      if !lite {
        if c.unsigned {
          guard numericType(c.type) else {
            throw PierError(L("design.invalidType", ["name": c.name]))
          }
          line += " UNSIGNED"
        }
        if !c.encoding.inherit {
          guard characterType(c.type) else { throw PierError(L("options.notText")) }
          line += " " + (try c.encoding.sql(using: server))
        }
      }
      if c.automatic && lite {
        line += " PRIMARY KEY AUTOINCREMENT"
      } else {
        if c.required || c.primary { line += " NOT NULL" }
        if c.automatic { line += " AUTO_INCREMENT" }
      }
      if c.unique { line += " UNIQUE" }
      if !c.value.isEmpty { line += " DEFAULT " + (try literal(c.value, lite: lite)) }
      if !lite && !c.comment.isEmpty {
        guard c.comment.unicodeScalars.count <= 1024 else {
          throw PierError(L("options.badColumnComment"))
        }
        line += " COMMENT " + (try literal(c.comment, lite: false))
      }
      lines.append(line)
    }
    if !keys.isEmpty && !(lite && keys.contains(where: \.automatic)) {
      lines.append("PRIMARY KEY (" + keys.map { SQL.ident($0.name) }.joined(separator: ", ") + ")")
    }
    if !lite && !options.nextID.isEmpty && !columns.contains(where: \.automatic) {
      throw PierError(L("options.notPrimary"))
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
  let form = Form(594)
  let limit = field("500"), order: NSPopUpButton, direction = popup(["ASC", "DESC"])
  var conditions = [(NSPopUpButton, NSPopUpButton, NSTextField)]()
  var columns = [NSButton]()
  let join = popup(["AND", "OR"])
  let fields: [String]
  let shape: TableShape
  init(_ shape: TableShape, fields: [String]) {
    self.fields = fields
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
    for name in fields {
      let b = NSButton(checkboxWithTitle: name, target: self, action: #selector(updateCount))
      b.toolTip = name
      b.cell?.lineBreakMode = .byTruncatingMiddle
      list.add(b)
      columns.append(b)
    }
    filterColumns()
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
  }
  func controlTextDidChange(_ n: Notification) { filterColumns() }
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
    var i = 0
    for b in columns {
      b.isHidden = !needle.isEmpty && !b.title.localizedCaseInsensitiveContains(needle)
      if b.isHidden { continue }
      b.box(7 + CGFloat(i % 3) * 188, 6 + CGFloat(i / 3) * 27, 180, 23)
      i += 1
    }
    list.frame.size = NSSize(width: 571, height: max(106, CGFloat((i + 2) / 3) * 27 + 8))
    list.scroll(.zero)
    updateCount()
  }
  func addCondition() {
    let column = popup([L("design.none")] + fields)
    let op = popup(["=", "!=", "<", "<=", ">", ">=", "LIKE", "IS NULL", "IS NOT NULL"])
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
    conditionRows.frame.size = NSSize(
      width: 570, height: max(108, CGFloat(conditions.count) * 35 + 6))
    for (i, (column, op, input)) in conditions.enumerated() {
      let y = CGFloat(i) * 35 + 5
      column.box(4, y, 196, 28)
      op.box(203, y, 121, 28)
      input.box(331, y, 198, 27)
      removeButtons[i].box(534, y, 32, 27)
      column.setAccessibilityLabel(L("design.condition") + " " + String(i + 1))
      op.setAccessibilityLabel(L("ui.operator"))
      input.setAccessibilityLabel(L("ui.value"))
    }
  }
  func sql() throws -> String {
    guard let n = Int(limit.stringValue), (1...100000).contains(n) else {
      throw PierError(L("design.limitError"))
    }
    let names = columns.enumerated().filter { $0.element.state == .on }.map {
      SQL.ident(fields[$0.offset])
    }
    var sql =
      "SELECT " + (names.isEmpty ? "*" : names.joined(separator: ", ")) + "\nFROM " + shape.target
    let filters = conditions.compactMap { (column, op, input) -> String? in
      guard column.indexOfSelectedItem > 0, let symbol = op.titleOfSelectedItem else { return nil }
      let left = SQL.ident(fields[column.indexOfSelectedItem - 1]) + " " + symbol
      return symbol.hasSuffix("NULL")
        ? left : left + " " + SQL.literal(input.stringValue, lite: shape.lite)
    }
    if !filters.isEmpty {
      sql +=
        "\nWHERE " + filters.joined(separator: join.indexOfSelectedItem == 0 ? " AND " : " OR ")
    }
    if order.indexOfSelectedItem > 0 {
      sql +=
        "\nORDER BY " + SQL.ident(fields[order.indexOfSelectedItem - 1])
        + (direction.indexOfSelectedItem == 0 ? " ASC" : " DESC")
    }
    return sql + "\nLIMIT \(n);"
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
    guard let window, window.attachedSheet == nil else { return }
    let designer = TableDesigner(database: database, lite: profile.lite)
    window.beginSheet(designer.panel) { [weak self] response in
      guard response == .OK, let self, SQL.sameName(self.database, designer.database),
        self.owner?.active === self, !self.profile.flag("readonly"),
        let statement = designer.accepted
      else { return }
      self.draft(statement)
    }
    designer.panel.makeFirstResponder(designer.tableName)
    if !profile.lite { designer.loadOptions(self) }
  }
  func composeQuery(search: Bool = false, filter: Bool = false) {
    guard let shape else {
      notice(L("ui.select_a_table_first"))
      return
    }
    let source = shape.target
    hint.stringValue = L("structure.read", ["name": shape.table])
    metadata(columnSQL(shape.table)) { [weak self] rows in
      guard let self, self.owner?.active === self, self.shape?.target == source else { return }
      self.hint.stringValue = source
      let fields = rows.compactMap { $0.first as? String }
      guard !fields.isEmpty else {
        notice(L("structure.fail"))
        return
      }
      if search {
        let value = field()
        value.box(0, 0, 478, 28)
        guard
          alert(
            L("menu.dataSearch"), source + "\n" + L("design.literal"), confirm: L("design.sql"),
            accessory: value), !value.stringValue.isEmpty
        else { return }
        self.newTab(
          sql: shape.search(value.stringValue, fields: fields), title: L("menu.dataSearch"),
          draft: true)
      } else {
        let builder = QueryComposer(shape, fields: fields)
        if filter { builder.limit.stringValue = "1000" }
        while alert(
          filter ? L("ui.filter_rows") : L("menu.builder"), source + "\n" + L("design.choices"),
          confirm: L("design.sql"),
          accessory: builder.form)
        {
          do {
            self.newTab(sql: try builder.sql(), title: shape.table, draft: true)
            return
          } catch { notice(error.localizedDescription) }
        }
      }
    }
  }
}
