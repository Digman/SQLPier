import AppKit

/// 正文只含 SQL。记录边界直接来自原文，避免用换行、注释或分号猜测右键目标。
struct HistoryLog {
  struct Row {
    let id: UUID
    let sql: NSRange
    let state: QueryRecord.State
    let time: String
    let milliseconds: Int?

    var duration: String {
      guard let ms = milliseconds else { return "—" }
      if ms < 100_000 { return "\(ms) ms" }
      if ms < 1_000_000 { return String(format: "%.1f s", Double(ms) / 1000) }
      return "\(ms / 1000) s"
    }
  }

  private static let clock: DateFormatter = {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = .autoupdatingCurrent
    format.dateFormat = "HH:mm:ss"
    return format
  }()

  static func record(at offset: Int, in rows: [Row]) -> UUID? {
    guard offset >= 0 else { return nil }
    return rows.first { NSLocationInRange(offset, $0.sql) }?.id
  }

  let text: String
  let rows: [Row]

  init(_ entries: [QueryRecord]) {
    var offset = 0
    text = entries.map(\.sql).joined(separator: "\n")
    rows = entries.map { entry in
      let sql = NSRange(location: offset, length: entry.sql.utf16.count)
      offset = NSMaxRange(sql) + 1
      return Row(id: entry.id, sql: sql, state: entry.state, time: Self.clock.string(from: entry.date),
        milliseconds: entry.milliseconds)
    }
  }
}

extension OutputText {
  // 窄分屏优先留出 SQL 正文。隐藏的时间和耗时仍可悬停查看。
  private static let historyFull: CGFloat = 146, historyCompact: CGFloat = 88
  var historyColumnWidth: CGFloat {
    bounds.width >= 360 ? Self.historyFull : bounds.width >= 235 ? Self.historyCompact : 22
  }

  func showHistory(_ entries: [QueryRecord]) {
    let log = HistoryLog(entries)
    string = log.text
    historyRows = log.rows
    guard !log.rows.isEmpty else { return }
    isRichText = false
    applyHistoryFont()
    scrollToBeginningOfDocument(nil)
  }

  func applyHistoryFont() {
    guard let storage = textStorage else { return }
    historyIndent = historyColumnWidth
    let style = Self.logParagraph(indent: historyIndent)
    let last = style.mutableCopy() as! NSMutableParagraphStyle
    last.paragraphSpacing = 10
    let source = storage.mutableString
    storage.beginEditing()
    storage.setAttributes([.font: TextRole.result.font, .foregroundColor: Design.text, .paragraphStyle: style],
      range: NSRange(location: 0, length: storage.length))
    for row in historyRows {
      let end = NSMaxRange(row.sql)
      if end < storage.length {
        let paragraph = source.paragraphRange(for: NSRange(location: end, length: 1))
        storage.addAttribute(.paragraphStyle, value: last, range: paragraph)
      }
      let elapsed = row.milliseconds.map { " · \($0) ms" } ?? ""
      storage.addAttribute(.toolTip, value: row.state.title + " · " + row.time + elapsed, range: row.sql)
    }
    storage.endEditing()
    needsDisplay = true
  }

  /// 以实际排版行定位，包含左侧标记和自动折行；正文下方的空白不属于最后一条。
  func historyOffset(at point: NSPoint) -> Int? {
    guard !historyRows.isEmpty, let lm = layoutManager, let container = textContainer else { return nil }
    let local = NSPoint(x: 0, y: point.y - textContainerOrigin.y)
    let glyph = lm.glyphIndex(for: local, in: container)
    guard glyph < lm.numberOfGlyphs else { return nil }
    let frame = lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
    guard local.y >= frame.minY, local.y < frame.maxY else { return nil }
    return lm.characterIndexForGlyph(at: glyph)
  }

  func drawHistoryMarks(in rect: NSRect) {
    guard let lm = layoutManager, let container = textContainer else { return }
    let origin = textContainerOrigin
    let chars = logCharacters(in: rect.insetBy(dx: 0, dy: -10), layout: lm, container: container)
    guard chars.length > 0 else { return }
    let left = origin.x + container.lineFragmentPadding
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedDigitSystemFont(ofSize: InterfaceType.caption, weight: .regular),
      .foregroundColor: Design.muted,
    ]
    for row in historyRows {
      if row.sql.location >= NSMaxRange(chars) { break }
      guard row.sql.location >= chars.location else { continue }
      let glyph = lm.glyphIndexForCharacter(at: row.sql.location)
      let frame = lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
      let icon: String, tint: NSColor
      switch row.state {
      case .success: (icon, tint) = ("checkmark.circle.fill", Design.positive)
      case .failed: (icon, tint) = ("xmark.circle.fill", Self.messageError)
      case .partial: (icon, tint) = ("exclamationmark.triangle.fill", .systemOrange)
      case .unknown: (icon, tint) = ("questionmark.circle.fill", .systemOrange)
      case .running: (icon, tint) = ("clock.fill", Design.accent)
      }
      drawLogMark(icon, tint: tint, left: left, frame: frame, divider: row.sql.location > 0)
      let center = origin.y + frame.midY
      if historyIndent == Self.historyFull {
        let time = row.time as NSString
        time.draw(at: NSPoint(x: left + 22, y: round(center - time.size(withAttributes: attrs).height / 2)),
          withAttributes: attrs)
      }
      if historyIndent >= Self.historyCompact {
        let value = row.duration as NSString
        let size = value.size(withAttributes: attrs)
        let right = left + historyIndent - 13
        if size.width <= 56 {
          value.draw(at: NSPoint(x: round(right - size.width), y: round(center - size.height / 2)),
            withAttributes: attrs)
        }
      }
    }
  }
}
