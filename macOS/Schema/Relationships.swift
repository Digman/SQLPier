import AppKit

struct SchemaMap {
  struct Field { let name: String, type: String, primary: Bool }
  struct Edge {
    let source: String, field: String, target: String, key: String
  }
  let fields: [String: [Field]]
  let names: [String]
  let edges: [Edge]
  init(columns: Cells, foreignKeys: Cells) {
    var tables = [String: [Field]]()
    for row in columns where row.count == 4 {
      let flag = cellText(row[3])
      tables[cellText(row[0]), default: []].append(
        Field(
          name: cellText(row[1]), type: cellText(row[2]),
          primary: flag == "PRI" || (Int(flag) ?? 0) > 0))
    }
    fields = tables
    names = tables.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    edges = foreignKeys.compactMap { row in
      guard row.count == 4 else { return nil }
      return Edge(
        source: cellText(row[0]), field: cellText(row[1]), target: cellText(row[2]),
        key: row[3] is NSNull ? "PK" : cellText(row[3]))
    }
  }
  static func queries(database: String, lite: Bool, focus: String? = nil)
    -> (columns: String, links: String)
  {
    let db = SQL.literal(database, lite: false)
    let name = focus.map { SQL.literal($0, lite: lite) }
    let sqliteName = name.map { " AND m.name = " + $0 } ?? ""
    let mysqlName = name.map { " AND c.TABLE_NAME = " + $0 } ?? ""
    let sqliteLinks = name.map { " AND (m.name = " + $0 + " OR f.`table` = " + $0 + ")" } ?? ""
    let mysqlLinks = name.map { " AND (TABLE_NAME = " + $0 + " OR REFERENCED_TABLE_NAME = " + $0 + ")" } ?? ""
    let columns =
      lite
      ? "SELECT m.name,c.name,c.type,c.pk FROM sqlite_schema AS m JOIN pragma_table_info(m.name) AS c WHERE m.type='table' AND m.name NOT GLOB 'sqlite_*'\(sqliteName) ORDER BY m.name,c.cid"
      : "SELECT c.TABLE_NAME,c.COLUMN_NAME,c.COLUMN_TYPE,c.COLUMN_KEY FROM information_schema.COLUMNS AS c JOIN information_schema.TABLES AS t ON t.TABLE_SCHEMA=c.TABLE_SCHEMA AND t.TABLE_NAME=c.TABLE_NAME WHERE c.TABLE_SCHEMA=\(db) AND t.TABLE_TYPE='BASE TABLE'\(mysqlName) ORDER BY c.TABLE_NAME,c.ORDINAL_POSITION"
    let links =
      lite
      ? "SELECT m.name,f.`from`,f.`table`,f.`to` FROM sqlite_schema AS m JOIN pragma_foreign_key_list(m.name) AS f WHERE m.type='table'\(sqliteLinks) ORDER BY m.name,f.id,f.seq"
      : "SELECT TABLE_NAME,COLUMN_NAME,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=\(db) AND REFERENCED_TABLE_SCHEMA=\(db) AND REFERENCED_TABLE_NAME IS NOT NULL\(mysqlLinks) ORDER BY TABLE_NAME,CONSTRAINT_NAME,ORDINAL_POSITION"
    return (columns, links)
  }

  /// Use the same origin for both reads. A new selection can retire the first
  /// request before its dependent foreign-key query has even started.
  static func read(
    from source: TableTarget, focus: String, current: @escaping () -> Bool,
    complete: @escaping (Result<SchemaMap, Error>) -> Void
  ) {
    guard let ws = source.workspace, current() else { return }
    let sql = queries(database: source.database, lite: ws.profile.lite, focus: focus)
    func rows(_ value: Result<Any, Error>) throws -> Cells {
      guard let data = try value.get() as? Object, let rows = data["rows"] as? Cells else {
        throw PierError(L("ui.invalid_result"))
      }
      guard !data.flag("truncated") else { throw PierError(L("map.limited")) }
      return rows
    }
    ws.readSchema(sql.columns, from: source) { [weak ws] first in
      guard let ws, current() else { return }
      do {
        let columns = try rows(first)
        ws.readSchema(sql.links, from: source) { second in
          guard current() else { return }
          complete(Result { try SchemaMap(columns: columns, foreignKeys: rows(second)) })
        }
      } catch { complete(.failure(error)) }
    }
  }
}

final class RelationshipCanvas: NSView {
  override var isFlipped: Bool { true }
  var map: SchemaMap
  var focus: String
  var navigate: ((String) -> Void)?
  var cards = [(NSRect, String)]()
  var links = [(NSPoint, NSPoint)]()
  init(_ map: SchemaMap, _ table: String) {
    self.map = map
    focus = table
    super.init(frame: .zero)
    select(table)
  }
  required init?(coder: NSCoder) { fatalError() }
  func select(_ table: String) {
    focus = table
    let fields = map.fields[table] ?? []
    cards = []
    links = []
    var y: CGFloat = 48
    for e in map.edges where e.target == table {
      cards.append((NSRect(x: 12, y: y, width: 206, height: 58), e.source))
      let row = fields.firstIndex { $0.name == e.key } ?? fields.firstIndex { $0.primary }
      links.append(
        (NSPoint(x: 218, y: y + 29), NSPoint(x: 266, y: row.map { CGFloat($0) * 26 + 101 } ?? 65)))
      y += 70
    }
    let leftBottom = y
    y = 48
    for e in map.edges where e.source == table {
      cards.append((NSRect(x: 582, y: y, width: 206, height: 58), e.target))
      let row = fields.firstIndex { $0.name == e.field }
      links.append(
        (NSPoint(x: 534, y: row.map { CGFloat($0) * 26 + 101 } ?? 65), NSPoint(x: 582, y: y + 29)))
      y += 70
    }
    setFrameSize(
      NSSize(width: 800, height: max(362, leftBottom, y, CGFloat(fields.count) * 26 + 108)))
    setAccessibilityLabel(table)
    needsDisplay = true
  }
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if let choice = cards.first(where: { $0.0.contains(point) })?.1 {
      navigate?(choice)
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    Design.surface.setFill()
    dirtyRect.intersection(bounds).fill()
    func text(
      _ s: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ color: NSColor = Design.text,
      _ bold: Bool = false
    ) {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      (s as NSString).draw(
        in: NSRect(x: x, y: y, width: width, height: 19),
        withAttributes: [
          .paragraphStyle: style, .foregroundColor: color,
          .font: NSFont.systemFont(ofSize: 12, weight: bold ? .semibold : .regular),
        ])
    }
    func card(_ frame: NSRect) {
      let box = NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8)
      Design.canvas.setFill()
      box.fill()
      Design.rule.setStroke()
      box.stroke()
    }
    let fields = map.fields[focus] ?? []
    card(NSRect(x: 266, y: 48, width: 268, height: CGFloat(fields.count) * 26 + 44))
    text(focus, 280, 60, 240, Design.accent, true)
    for (i, f) in fields.enumerated() {
      let y = CGFloat(i) * 26 + 93
      guard y + 20 >= dirtyRect.minY, y <= dirtyRect.maxY else { continue }
      text(f.name, 280, y, 139, Design.text, f.primary)
      text(f.type, 424, y, 73, Design.muted)
      if f.primary { text("PK", 505, y, 24, Design.positive, true) }
    }
    text(L("map.in"), 16, 16, 196, Design.muted, true)
    text(L("map.out"), 586, 16, 196, Design.muted, true)
    let incoming = map.edges.filter { $0.target == focus }
    let outgoing = map.edges.filter { $0.source == focus }
    if incoming.isEmpty { text(L("map.same"), 16, 66, 203, Design.muted) }
    if outgoing.isEmpty { text(L("map.same"), 586, 66, 203, Design.muted) }
    for (i, e) in (incoming + outgoing).enumerated() {
      let (box, title) = cards[i]
      let (a, b) = links[i]
      let path = NSBezierPath()
      path.move(to: a)
      path.curve(
        to: b, controlPoint1: NSPoint(x: a.x + 25, y: a.y),
        controlPoint2: NSPoint(x: b.x - 25, y: b.y))
      path.move(to: NSPoint(x: b.x - 5, y: b.y - 4))
      path.line(to: b)
      path.line(to: NSPoint(x: b.x - 5, y: b.y + 4))
      Design.accent.setStroke()
      path.lineWidth = 1.4
      path.stroke()
      card(box)
      text(title, box.minX + 11, box.minY + 9, 184, Design.accent, true)
      text(e.field + " → " + e.key, box.minX + 11, box.minY + 32, 184, Design.muted)
    }
  }
}

final class RelationshipBrowser: NSObject {
  let body = Panel(Design.canvas)
  let names: SchemaNamePicker
  let canvas: RelationshipCanvas, scroll: NSScrollView
  let count = label("", InterfaceType.caption)
  let spinner = NSProgressIndicator()
  lazy var inspect = Button(L("structure.open"), "list.bullet.rectangle") { [weak self] in
    self?.open(structure: true)
  }
  lazy var browse = Button(L("classic.table_data"), "tablecells") { [weak self] in
    self?.open(structure: false)
  }
  lazy var refresh = Button("", "arrow.clockwise", tip: L("ui.refresh")) { [weak self] in
    guard let self else { return }
    self.choose(self.names.control.stringValue, force: true)
  }
  private var request = 0
  private var origin: TableTarget?
  private weak var panel: ToolPanel?
  private var loading = false

  init(_ map: SchemaMap, table: String) {
    let name = map.fields[table] == nil ? map.names.first ?? "" : table
    names = SchemaNamePicker(L("diff.name"), names: map.names)
    canvas = RelationshipCanvas(map, name)
    scroll = scrollPane(canvas, horizontal: true)
    super.init()
    body.setFrameSize(NSSize(width: 816, height: 425))
    names.reset(name)
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    count.textColor = Design.muted
    count.lineBreakMode = .byTruncatingTail
    scroll.backgroundColor = Design.surface
    body.add(names.control, refresh, inspect, browse, count, spinner, scroll)
    body.onResize = { [weak self] in self?.layout() }
    canvas.navigate = { [weak self] table in self?.choose(table) }
    names.select = { [weak self] table in self?.choose(table) }
    names.changed = { [weak self] in
      guard let self else { return }
      if self.loading {
        self.request += 1
        self.spinner.stopAnimation(nil)
        self.loading = false
        self.count.stringValue = ""
      }
      self.updateActions()
    }
    update(map, name)
    layout()
  }

  private func layout() {
    let w = body.bounds.width, h = body.bounds.height
    let edge = DialogActions(width: w, centerY: h - 26).trailing([(browse, 128), (inspect, 144)])
    let summaryWidth = min(250, max(148, ceil(count.intrinsicContentSize.width) + 8))
    let stacked = edge < 148 + 88 + summaryWidth
    let controlWidth = min(355, max(148, edge - 88 - (stacked ? 0 : summaryWidth)))
    names.control.box(16, h - 38, controlWidth, 26)
    refresh.box(controlWidth + 24, h - 40, 28, 28)
    spinner.box(controlWidth + 58, h - 33, 16, 16)
    if stacked {
      count.box(16, h - 64, w - 32, 20)
    } else {
      count.box(controlWidth + 77, h - 36, edge - controlWidth - 88, 20)
    }
    scroll.box(0, 0, w, h - (stacked ? 72 : 51))
  }

  private func updateActions() {
    let valid = !loading && !canvas.focus.isEmpty && SQL.sameName(names.control.stringValue, canvas.focus)
    inspect.isEnabled = valid
    browse.isEnabled = valid
  }

  private func update(_ map: SchemaMap, _ table: String) {
    canvas.map = map
    canvas.select(table)
    canvas.scroll(.zero)
    scroll.isHidden = table.isEmpty
    names.reset(table)
    count.stringValue = L("map.summary", ["tables": String(map.names.count), "links": String(map.edges.count)])
    count.toolTip = count.stringValue + "\n" + L("map.help")
    count.textColor = Design.muted
    layout()
    updateActions()
  }

  func present(_ ws: Workspace, table: String) {
    origin = TableTarget(ws)
    names.update(ws.nodes.first?.children.filter { $0.kind == "table" }.map(\.title) ?? [])
    let title = L("menu.relationships") + " · " + ws.database
    guard let page = ws.openPage(.relationships, title: title, content: body, retaining: self) else { return }
    panel = page
    page.focus(names.control)
    let initial = table.isEmpty ? names.names.first ?? "" : table
    if initial.isEmpty { count.stringValue = L("diff.name") }
    else { choose(initial) }
  }

  private func choose(_ name: String, force: Bool = false) {
    guard StoredObject.valid(name) else { return }
    if !force && canvas.map.fields[name] != nil {
      request += 1
      loading = false
      spinner.stopAnimation(nil)
      update(canvas.map, name)
      return
    }
    guard let origin, let ws = origin.workspace, let tab = origin.tab, panel?.source === tab,
      SQL.sameName(tab.dbName, origin.database) else { return }
    names.reset(name)
    request += 1
    let ticket = request, profile = ws.profile, database = origin.database
    loading = true
    updateActions()
    spinner.startAnimation(nil)
    count.textColor = Design.muted
    count.stringValue = L("ui.loading_2")
    let current = { [weak self, weak tab] in
      guard let self, let tab else { return false }
      return self.request == ticket && self.panel?.source === tab && !tab.closedSession
    }
    SchemaMap.read(from: origin, focus: name, current: current) { [weak self, weak tab] result in
      guard let self, let tab, current() else { return }
      self.spinner.stopAnimation(nil)
      self.loading = false
      do {
        let map = try result.get()
        guard SQL.sameName(tab.dbName, database), tab.profile.num("revision") == profile.num("revision"),
          let actual = map.names.first(where: { SQL.sameName($0, name) })
        else { throw PierError(L("map.empty")) }
        self.update(map, actual)
      } catch {
        self.count.stringValue = error.localizedDescription
        self.count.toolTip = error.localizedDescription
        self.count.textColor = .systemRed
        self.layout()
        self.updateActions()
      }
    }
  }

  private func open(structure: Bool) {
    guard !loading, let origin, let ws = origin.workspace, let tab = origin.tab, ws.current === tab,
      ws.owner?.active === ws, panel?.source === tab,
      SQL.sameName(ws.database, origin.database), SQL.sameName(names.control.stringValue, canvas.focus),
      !canvas.focus.isEmpty, !tab.closedSession else { return }
    let target = TableShape(database: origin.database, table: canvas.focus, lite: ws.profile.lite, view: false)
    if structure { ws.presentStructure(target) }
    else { ws.openTable(target) }
  }
}

extension Workspace {
  func relationships() {
    guard !database.isEmpty, let owner, let tab = current else {
      notice(L("ui.choose_a_database"))
      return
    }
    if let existing = owner.toolsOpen.first(where: {
      $0.source === tab && $0.workKind == .relationships
    }) {
      existing.displayTool()
      return
    }
    let selected = shape.flatMap { $0.view ? nil : $0.table } ?? ""
    let browser = RelationshipBrowser(SchemaMap(columns: [], foreignKeys: []), table: "")
    browser.present(self, table: selected)
  }
}
