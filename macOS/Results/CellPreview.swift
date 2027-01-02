import AppKit

/// A bounded, display-only projection of a value already on the page.
struct CellPreview {
  let name: String
  private(set) var kind = ""
  private(set) var body = ""
  private(set) var detail = ""
  private(set) var footnote = ""
  private(set) var image: NSImage?
  private(set) var placeholder = false

  init(
    _ value: Any, name: String, type: String = "", zone: TimeZone, prettyJSON: Bool,
    regions: IPRegionStore? = nil
  ) {
    self.name = name
    if let ref = value as? DeferredCell {
      kind = type
      body = ref.description
      footnote = L("preview.open")
      return
    }
    if value is NSNull {
      kind = type.isEmpty ? "SQL" : type
      body = "NULL"
      placeholder = true
      return
    }
    if let binary = value as? BinaryCell {
      showBinary(binary, type: type, pretty: prettyJSON)
      return
    }
    let raw = cellText(value)
    if let stamp = CellTimestamp(raw, column: name, zone: zone) {
      kind = L(stamp.milliseconds ? "preview.milliseconds" : "preview.seconds")
      body = stamp.local
      detail = stamp.utc ?? ""
      footnote = raw
      return
    }
    if let regions, let ip = PreviewIP(raw, column: name, type: type) {
      kind = "IPv\(ip.version)"
      let address = ip.lookupBytes
      do {
        if let special = PreviewIP.special(address) {
          body = special
        } else if let region = try regions.lookup(address) {
          body = region.area
          detail = region.isp
        }
      } catch { body = L("ip.invalid") }
      if body.isEmpty { body = ip.display } else { footnote = ip.display }
      return
    }
    let numeric = value is SQLiteNumber || value is NSNumber
    let format = type.isEmpty ? L(numeric ? "preview.number" : "ui.text") : type
    showText(raw, format: format, pretty: prettyJSON)
  }

  private mutating func showText(_ raw: String, format: String, pretty: Bool) {
    let count = raw.utf8.count
    let size = L("field.count", ["bytes": count.formatted()])
    kind = format + " · " + size
    guard !raw.isEmpty else {
      body = L("field.empty")
      placeholder = true
      return
    }
    var text = raw
    if count <= 8192, let first = raw.utf8.first(where: { ![9, 10, 13, 32].contains($0) }),
      first == 91 || first == 123 {
      let bytes = Data(raw.utf8)
      if pretty, let formatted = FieldCodec.json(bytes) {
        kind = "JSON · " + size
        text = formatted
      } else if !pretty && FieldCodec.validJSON(bytes) {
        kind = "JSON · " + size
      }
    }
    // Stop at a scalar boundary even for a long unbroken string.
    body = String(text.unicodeScalars.prefix(2048))
    if body.utf8.count < text.utf8.count { footnote = L("preview.more") }
    body = body.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .replacingOccurrences(of: "\0", with: "␀")
  }

  private mutating func showBinary(_ cell: BinaryCell, type: String, pretty: Bool) {
    let format = type.isEmpty ? L(cell.textStorage ? "ui.text" : "field.binary") : type
    let encoded = cell.description
    guard encoded.hasPrefix("base64:") else { kind = format; return }
    let length = encoded.utf8.count - 7
    let padding = encoded.hasSuffix("==") ? 2 : encoded.hasSuffix("=") ? 1 : 0
    let count = max(0, length / 4 * 3 - padding)
    let size = L("field.count", ["bytes": count.formatted()])
    kind = format + " · " + size
    guard count > 0 else {
      body = L(cell.textStorage ? "field.empty" : "field.emptyBinary")
      placeholder = true
      return
    }
    // Decode only a prefix for large inline BLOBs. A hover never opens a field stream.
    let data = count <= 1 << 20 ? cell.bytes : Data(base64Encoded: String(encoded.dropFirst(7).prefix(32)))
    guard let data else { body = L("field.binary"); return }
    if cell.textStorage, count == data.count, let text = String(exactBytes: data) {
      showText(text, format: format, pretty: pretty)
    } else if !cell.textStorage, count == data.count,
      let thumbnail = FieldSheet.imagePreview(data, maxPixels: 400) {
      image = thumbnail
      kind = L("ui.image") + " · " + size
    } else {
      body = FieldCodec.hex(data.prefix(24))
      if count > 24 { footnote = L("preview.more") }
    }
  }
}

/// Non-interactive so a click or double-click always goes to the underlying grid.
final class CellPreviewCard: NSView {
  private let value: CellPreview
  private let title: NSAttributedString
  private let kind: NSAttributedString
  private let content: NSAttributedString
  private let secondary: NSAttributedString
  private let hint: NSAttributedString
  private let contentHeight: CGFloat
  private let imageSize: NSSize
  private let inset: CGFloat = 12
  private let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
  override var isFlipped: Bool { true }

  init(_ preview: CellPreview, available: CGFloat) {
    value = preview
    let font = NSFont.monospacedSystemFont(ofSize: InterfaceType.body, weight: .regular)
    let caption = NSFont.systemFont(ofSize: InterfaceType.caption)
    let line = NSMutableParagraphStyle()
    line.lineBreakMode = .byTruncatingTail
    func text(_ string: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
      NSAttributedString(string: string, attributes: [
        .font: font, .foregroundColor: color, .paragraphStyle: line,
      ])
    }
    title = text(preview.name, .systemFont(ofSize: InterfaceType.body, weight: .semibold), Design.text)
    kind = text(preview.kind, caption, Design.muted)
    secondary = text(preview.detail, font, Design.muted)
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byCharWrapping
    style.lineSpacing = 2
    content = NSAttributedString(string: preview.body, attributes: [
      .font: font, .foregroundColor: preview.placeholder ? Design.muted : Design.text,
      .paragraphStyle: style,
    ])
    let size = preview.image?.size ?? .zero
    let factor = min(1, 200 / max(1, size.width, size.height))
    imageSize = NSSize(width: ceil(size.width * factor), height: ceil(size.height * factor))
    let heading = title.size().width + kind.size().width + 22
    let desired = max(heading, content.size().width + 2, secondary.size().width + 2,
      imageSize.width, (preview.footnote as NSString).size(withAttributes: [.font: caption]).width)
    let width = min(available, 440, max(184, ceil(desired) + 2 * inset))
    let space = NSSize(width: max(1, width - 2 * inset), height: .greatestFiniteMagnitude)
    let height = ceil(content.boundingRect(with: space, options: options).height)
    let maximum = 8 * ceil(font.ascender - font.descender + font.leading + 2)
    let clipped = height > maximum
    contentHeight = preview.image == nil ? max(16, min(height, maximum)) : imageSize.height
    hint = text(clipped ? L("preview.more") : preview.footnote, caption, Design.muted)
    let bottom = (secondary.length > 0 ? 20 : 0) + (hint.length > 0 ? 21 : 0)
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: 48 + contentHeight + CGFloat(bottom)))
    wantsLayer = true
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.17)
    shadow.shadowBlurRadius = 8
    shadow.shadowOffset = NSSize(width: 0, height: -2)
    self.shadow = shadow
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
    Design.surface.setFill()
    outline.fill()
    Design.rule.setStroke()
    outline.stroke()
    let width = bounds.width - 2 * inset
    let right = min(ceil(kind.size().width), max(0, width - 62))
    title.draw(in: NSRect(x: inset, y: 8, width: width - right - 10, height: 16))
    kind.draw(in: NSRect(x: bounds.width - inset - right, y: 9, width: right, height: 15))
    Design.rule.setFill()
    NSRect(x: inset, y: 30, width: width, height: 1).fill()
    var y: CGFloat = 38
    if let image = value.image {
      let rect = NSRect(x: floor(bounds.midX - imageSize.width / 2), y: y,
        width: imageSize.width, height: imageSize.height)
      image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    } else {
      content.draw(with: NSRect(x: inset, y: y, width: width, height: contentHeight),
        options: options.union(.truncatesLastVisibleLine))
    }
    y += contentHeight
    if secondary.length > 0 {
      secondary.draw(in: NSRect(x: inset, y: y + 4, width: width, height: 16))
      y += 20
    }
    if hint.length > 0 {
      hint.draw(in: NSRect(x: inset, y: y + 6, width: width, height: 15))
    }
  }
}
/// One dwell timer for the pane, independent of the number of rows and columns.
final class CellHover: NSResponder {
  private struct Hit: Equatable {
    let preview: Bool
    let row: Int
    let column: Int
  }
  private weak var tab: QueryPane?
  private var pending: Hit?
  private var origin = NSPoint.zero
  private var revision = 0
  private var monitor: Any?
  private(set) var card: CellPreviewCard?

  func attach(to tab: QueryPane) {
    self.tab = tab
    for table in [tab.grid as NSTableView, tab.preview.table] {
      table.addTrackingArea(NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
        owner: self, userInfo: nil))
    }
  }

  private func hit(at location: NSPoint) -> Hit? {
    guard let tab, tab.mode.isEmpty || tab.mode == "classic.table_data" else { return nil }
    let preview = !tab.mode.isEmpty
    let table: EditableTable = preview ? tab.preview.table : tab.grid
    let point = table.convert(location, from: nil)
    guard table.acceptsGridInput, table.visibleRect.contains(point), !table.isHiddenOrHasHiddenAncestor
    else { return nil }
    if let header = table.headerView, header.visibleRect.contains(header.convert(location, from: nil)) {
      return nil
    }
    let row = table.row(at: point)
    guard row >= 0 else { return nil }
    let pinned = preview && tab.preview.table.layoutState.covers(location)
    let column = pinned ? 0 : table.column(at: point)
    guard column >= 0 else { return nil }
    return Hit(preview: preview, row: row, column: column)
  }

  override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
  override func mouseExited(with event: NSEvent) { dismiss() }
  override func mouseMoved(with event: NSEvent) {
    let location = event.locationInWindow
    guard let hit = hit(at: location), NSEvent.pressedMouseButtons == 0 else {
      dismiss()
      return
    }
    if hit == pending, card != nil || hypot(location.x - origin.x, location.y - origin.y) < 5 { return }
    dismiss()
    origin = location
    pending = hit
    perform(#selector(show), with: nil, afterDelay: 0.48)
  }

  private func current(_ hit: Hit) -> QueryPane? {
    guard let tab, let window = tab.window, window.isKeyWindow, window.attachedSheet == nil,
      !tab.gridEditing.pending, !tab.pendingStart, !tab.closedSession,
      NSEvent.pressedMouseButtons == 0, self.hit(at: window.mouseLocationOutsideOfEventStream) == hit,
      hit.preview ? tab.previewActive && !tab.previewLoading : tab.canUseGrid
    else { return nil }
    return tab
  }

  @objc private func show() {
    guard let hit = pending, let tab = current(hit) else { dismiss(); return }
    let table: NSTableView = hit.preview ? tab.preview.table : tab.grid
    let rows = hit.preview ? tab.preview.rows : tab.display
    guard table.tableColumns.indices.contains(hit.column),
      let index = Int(table.tableColumns[hit.column].identifier.rawValue),
      rows.indices.contains(hit.row), rows[hit.row].indices.contains(index)
    else { dismiss(); return }
    let value = rows[hit.row][index]
    let name = table.tableColumns[hit.column].title
    var type = ""
    if hit.preview, tab.preview.fieldTypes.indices.contains(index) {
      type = tab.preview.fieldTypes[index]
    } else if let fields = hit.preview ? tab.tableSnapshot?.fields : tab.fields,
      fields.indices.contains(index), fields[index].count >= 2, SQL.sameName(cellText(fields[index][0]), name) {
      type = cellText(fields[index][1])
    }
    let fieldType = type
    let zone = Preferences.timestampZone, pretty = Preferences.prettyJSON
    let token = revision, regions = IPRegionSettings.current
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let preview = CellPreview(value, name: name, type: fieldType, zone: zone, prettyJSON: pretty, regions: regions)
      DispatchQueue.main.async { [weak self] in
        guard let self, token == self.revision, regions === IPRegionSettings.current else { return }
        self.present(preview, for: hit)
      }
    }
  }

  private func present(_ preview: CellPreview, for hit: Hit) {
    guard let tab = current(hit), let window = tab.window, let host = window.contentView else {
      dismiss()
      return
    }
    let table: NSTableView = hit.preview ? tab.preview.table : tab.grid
    let area = host.bounds.insetBy(dx: 8, dy: 8)
    let anchor = table.convert(table.rect(ofRow: hit.row), to: host)
    let point = host.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    let view = CellPreviewCard(preview, available: area.width)
    let size = view.frame.size
    let after = anchor.maxY + 6
    let before = anchor.minY - size.height - 6
    let fitsAfter = after + size.height <= area.maxY
    let y = fitsAfter && (host.isFlipped || before < area.minY) ? after : before
    guard y >= area.minY, y + size.height <= area.maxY else { dismiss(); return }
    view.setFrameOrigin(NSPoint(x: min(max(point.x - 18, area.minX), area.maxX - size.width), y: y))
    host.addSubview(view, positioned: .above, relativeTo: nil)
    card = view
    let center = NotificationCenter.default
    for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
      NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
      center.addObserver(self, selector: #selector(changed(_:)), name: name, object: window)
    }
    if let clip = table.enclosingScrollView?.contentView {
      for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
        center.addObserver(self, selector: #selector(changed(_:)), name: name, object: clip)
      }
    }
    monitor = NSEvent.addLocalMonitorForEvents(
      matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    ) { [weak self] event in
      self?.dismiss()
      return event
    }
  }

  @objc private func changed(_ notification: Notification) { dismiss() }

  func dismiss() {
    guard pending != nil else { return }
    pending = nil
    revision &+= 1
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(show), object: nil)
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    if let card {
      NotificationCenter.default.removeObserver(self)
      card.removeFromSuperview()
      self.card = nil
    }
  }
}
