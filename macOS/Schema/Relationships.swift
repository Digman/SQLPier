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
  static func read(_ profile: Object, database: String) throws -> SchemaMap {
    let db = SQL.literal(database, lite: false)
    func rows(_ sql: String) throws -> Cells {
      guard
        let r = try RPC.call([
          "op": "query", "id": profile.str("id"), "revision": profile.num("revision"), "sql": sql,
        ]) as? Object
      else { throw PierError(L("ui.invalid_result")) }
      guard !r.flag("truncated") else { throw PierError(L("map.limited")) }
      return r.rows
    }
    let columns =
      profile.lite
      ? "SELECT m.name,c.name,c.type,c.pk FROM sqlite_schema AS m JOIN pragma_table_info(m.name) AS c WHERE m.type='table' AND m.name NOT GLOB 'sqlite_*' ORDER BY m.name,c.cid"
      : "SELECT c.TABLE_NAME,c.COLUMN_NAME,c.COLUMN_TYPE,c.COLUMN_KEY FROM information_schema.COLUMNS AS c JOIN information_schema.TABLES AS t ON t.TABLE_SCHEMA=c.TABLE_SCHEMA AND t.TABLE_NAME=c.TABLE_NAME WHERE c.TABLE_SCHEMA=\(db) AND t.TABLE_TYPE='BASE TABLE' ORDER BY c.TABLE_NAME,c.ORDINAL_POSITION"
    let links =
      profile.lite
      ? "SELECT m.name,f.`from`,f.`table`,f.`to` FROM sqlite_schema AS m JOIN pragma_foreign_key_list(m.name) AS f WHERE m.type='table' ORDER BY m.name,f.id,f.seq"
      : "SELECT TABLE_NAME,COLUMN_NAME,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=\(db) AND REFERENCED_TABLE_SCHEMA=\(db) AND REFERENCED_TABLE_NAME IS NOT NULL ORDER BY TABLE_NAME,CONSTRAINT_NAME,ORDINAL_POSITION"
    return try SchemaMap(columns: rows(columns), foreignKeys: rows(links))
  }
}

final class RelationshipCanvas: NSView {
  override var isFlipped: Bool { true }
  let map: SchemaMap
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
    if let choice = cards.first(where: { $0.0.contains(point) })?.1, map.fields[choice] != nil {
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
  let body = NSView(frame: NSRect(x: 0, y: 0, width: 816, height: 425))
  let picker: NSPopUpButton, canvas: RelationshipCanvas, scroll: NSScrollView
  init(_ map: SchemaMap, table: String) {
    let name = map.fields[table] == nil ? map.names.first ?? "" : table
    picker = popup(map.names, name)
    canvas = RelationshipCanvas(map, name)
    scroll = scrollPane(canvas, horizontal: true)
    super.init()
    picker.box(0, 386, 390, 31)
    picker.target = self
    picker.action = #selector(selectTable)
    let count = label(
      L("map.summary", ["tables": String(map.names.count), "links": String(map.edges.count)]))
    count.textColor = Design.muted
    count.alignment = .right
    count.box(402, 390, 410, 20)
    scroll.box(0, 0, 816, 377)
    scroll.backgroundColor = Design.surface
    body.add(picker, count, scroll)
    canvas.navigate = { [weak self] table in
      self?.picker.selectItem(withTitle: table)
      self?.selectTable()
    }
  }
  @objc func selectTable() {
    if let name = picker.titleOfSelectedItem {
      canvas.select(name)
      canvas.scroll(.zero)
    }
  }
}

extension Workspace {
  func relationships() {
    guard !database.isEmpty else {
      notice(L("ui.choose_a_database"))
      return
    }
    let db = database
    let p = profile
    let version = refreshID
    let selected = shape?.table ?? ""
    hint.stringValue = L("ui.loading_2")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try SchemaMap.read(p, database: db) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.refreshID == version, SQL.sameName(self.database, db) else { return }
        self.hint.stringValue = profileLabel(p.str("mode"))
        guard self.owner?.active === self, let window = self.window, window.isKeyWindow,
          window.attachedSheet == nil
        else { return }
        do {
          let map = try result.get()
          guard !map.names.isEmpty else {
            notice(L("map.empty"))
            return
          }
          let browser = RelationshipBrowser(map, table: selected)
          let dialog = FormDialog(L("menu.relationships"), db + "  ·  " + L("map.help"),
            confirm: L("structure.open"), content: browser.body, symbol: "point.3.connected.trianglepath.dotted",
            defaultAction: true)
          if dialog.run(), self.owner?.active === self, self.refreshID == version,
            SQL.sameName(self.database, db)
          {
            self.presentStructure(
              TableShape(database: db, table: browser.canvas.focus, lite: p.lite, view: false))
          }
        } catch { notice(L("ui.request_failed"), error.localizedDescription) }
      }
    }
  }
}
