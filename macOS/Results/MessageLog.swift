import AppKit

extension OutputText {
  static let messageError = NSColor(name: nil) { appearance in
    let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    var color = NSColor.systemRed
    appearance.performAsCurrentDrawingAppearance {
      color = color.blended(withFraction: 0.25, of: dark ? .white : .black) ?? color
    }
    return color
  }

  func showMessages(_ output: (text: String, rows: [QueryMessages.Row])) {
    string = output.text
    messageRows = output.rows
    if !messageRows.isEmpty { isRichText = false }
    applyResultFont()
    scrollToBeginningOfDocument(nil)
  }

  func applyResultFont() {
    if !historyRows.isEmpty { applyHistoryFont(); return }
    let result = TextRole.result.font
    guard !messageRows.isEmpty, let storage = textStorage else {
      font = result
      return
    }
    let source = storage.mutableString
    let size = max(InterfaceType.body, result.pointSize)
    let title = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
    let regular = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
    let paragraph = Self.logParagraph(indent: 22)
    let header = paragraph.mutableCopy() as! NSMutableParagraphStyle
    header.paragraphSpacing = 3
    let gap = NSMutableParagraphStyle()
    gap.minimumLineHeight = DialogActions.gap + 2
    gap.maximumLineHeight = gap.minimumLineHeight
    let verify = L("ui.verify_outcome")
    storage.beginEditing()
    storage.setAttributes([.font: result, .foregroundColor: Design.text, .paragraphStyle: paragraph],
      range: NSRange(location: 0, length: storage.length))
    for row in messageRows {
      let range = row.summary
      if range.location > 0 {
        storage.addAttributes([.paragraphStyle: gap, .font: NSFont.systemFont(ofSize: 8)],
          range: NSRange(location: range.location - 1, length: 1))
      }
      guard range.length > 0 else { continue }
      let color: NSColor = row.state == .success ? Design.muted : Design.text
      storage.addAttributes([.font: regular, .foregroundColor: color, .paragraphStyle: header], range: range)
      let divider = source.range(of: " · ", options: [], range: range)
      let first = divider.location == NSNotFound ? range : NSRange(location: range.location,
        length: divider.location - range.location)
      switch row.state {
      case .success:
        storage.addAttributes([.font: title, .foregroundColor: Design.text], range: first)
      case .warning:
        storage.addAttribute(.font, value: title, range: first)
      case .failure:
        // 只强调已知前缀与错误码，不把服务端的多行错误整段染红。
        if source.range(of: verify, options: .anchored, range: range).location != NSNotFound {
          storage.addAttributes([.font: title, .foregroundColor: Self.messageError], range: first)
        }
        let error = source.range(of: #"\bERROR [0-9]{4,5} \([A-Z0-9]{5}\)"#,
          options: .regularExpression, range: range)
        if error.location != NSNotFound {
          storage.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: size, weight: .semibold),
            .foregroundColor: Self.messageError], range: error)
        }
      }
    }
    storage.endEditing()
    highlightedRows.removeAll()
    needsDisplay = true
  }

  /// 仅给可见记录着色。每段从代码态开始，未闭合引号和注释不会跨入下一条。
  func highlightVisibleSQL() {
    guard !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty, let tab,
      let storage = textStorage, let lm = layoutManager, let container = textContainer else { return }
    let chars = logCharacters(in: visibleRect, layout: lm, container: container)
    guard chars.length > 0 else { return }
    func paint(_ sql: NSRange, _ index: Int) {
      guard sql.length <= SQLPreview.highlightLimit, !highlightedRows.contains(index),
        NSIntersectionRange(sql, chars).length > 0 else { return }
      highlightedRows.insert(index)
      SQLLex.color(storage.mutableString, in: sql, from: .code, words: tab.editor.vocabulary, layout: lm)
    }
    for (index, row) in messageRows.enumerated() {
      if row.summary.location >= NSMaxRange(chars) { break }
      if let sql = row.sql { paint(sql, index) }
    }
    for (index, row) in historyRows.enumerated() {
      if row.sql.location >= NSMaxRange(chars) { break }
      paint(row.sql, index)
    }
  }

  func drawMessageMarks(in rect: NSRect) {
    guard let lm = layoutManager, let container = textContainer else { return }
    let origin = textContainerOrigin
    let chars = logCharacters(in: rect.insetBy(dx: 0, dy: -10), layout: lm, container: container)
    guard chars.length > 0 else { return }
    let left = origin.x + container.lineFragmentPadding
    for row in messageRows {
      if row.summary.location >= NSMaxRange(chars) { break }
      guard row.summary.length > 0, row.summary.location >= chars.location else { continue }
      let glyph = lm.glyphIndexForCharacter(at: row.summary.location)
      let frame = lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
      let name: String, tint: NSColor
      switch row.state {
      case .success: (name, tint) = ("checkmark.circle.fill", Design.positive)
      case .failure: (name, tint) = ("xmark.circle.fill", Self.messageError)
      case .warning: (name, tint) = ("exclamationmark.triangle.fill", .systemOrange)
      }
      drawLogMark(name, tint: tint, left: left, frame: frame, divider: row.summary.location > 0)
    }
  }

  func drawLogMark(_ name: String, tint: NSColor, left: CGFloat, frame: NSRect, divider: Bool) {
    let origin = textContainerOrigin
    if divider {
      Design.rule.setFill()
      NSRect(x: left, y: floor(origin.y + frame.minY) - 5, width: max(0, bounds.width - 2 * left),
        height: 1 / (window?.backingScaleFactor ?? 1)).fill()
    }
    // 填充图标的符号层和底色层需要分色，单色调色板会把勾、叉一起填满。
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)
        .applying(.init(paletteColors: [Design.canvas, tint])))
    else { return }
    let point = NSPoint(x: round(left + 7 - image.size.width / 2),
      y: round(origin.y + frame.midY - image.size.height / 2))
    image.draw(in: NSRect(origin: point, size: image.size), from: .zero, operation: .sourceOver,
      fraction: 1, respectFlipped: true, hints: nil)
  }
}
