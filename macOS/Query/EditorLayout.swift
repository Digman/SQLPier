import AppKit

struct EditorLayout: Equatable {
  static let spacings = 0...12
  static let tabWidths = [0, 2, 4, 8]
  var spacing = 2
  var tabWidth = 0
  var wraps = true
  var numbers = true
  var highlightsLine = true

  init(storage: UserDefaults? = nil) {
    guard let storage else { return }
    if let value = storage.object(forKey: "editor.spacing") as? Int, Self.spacings.contains(value) {
      spacing = value
    }
    let width = storage.integer(forKey: "editor.tabWidth")
    if Self.tabWidths.contains(width) { tabWidth = width }
    wraps = storage.object(forKey: "editor.wrap") as? Bool ?? true
    numbers = storage.object(forKey: "showNumbers") as? Bool ?? true
    // 旧版本隐藏行号时也隐藏了当前行高亮。首次调整后两个开关独立保存。
    highlightsLine = storage.object(forKey: "editor.highlightLine") as? Bool ?? numbers
  }

  func persist(in storage: UserDefaults) {
    storage.set(spacing, forKey: "editor.spacing")
    storage.set(tabWidth, forKey: "editor.tabWidth")
    storage.set(wraps, forKey: "editor.wrap")
    storage.set(highlightsLine, forKey: "editor.highlightLine")
    storage.set(numbers, forKey: "showNumbers")
  }

  func paragraph(font: NSFont) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = CGFloat(spacing)
    if tabWidth > 0 {
      style.tabStops = []
      style.defaultTabInterval = CGFloat(tabWidth) * (" " as NSString).size(withAttributes: [.font: font]).width
    } else if !wraps, let stop = style.tabStops.first {
      // 默认制表位用尽后，TextKit 即使在无限宽的容器中也会另起一行。
      style.defaultTabInterval = stop.location
    }
    return style
  }
}

extension Preferences {
  static var editorLayout = EditorLayout(storage: previewFolder == nil ? storage : nil) {
    didSet {
      guard oldValue != editorLayout else { return }
      if previewFolder == nil { editorLayout.persist(in: storage) }
      for window in (NSApp.delegate as? App)?.windows ?? [] {
        for workspace in window.workspaces {
          for tab in workspace.tabs { tab.editor.applyEditorLayout() }
        }
      }
    }
  }
}

extension Editor {
  /// 仅供查询页和设置预览使用。排版不经过文本编辑、撤销或 SQL 草稿变更路径。
  func applyEditorLayout() {
    guard let scroll = enclosingScrollView, let container = textContainer else { return }
    let layout = Preferences.editorLayout
    let face = TextRole.sql.font
    let changedFont = font != face || typingAttributes[.font] as? NSFont != face
    let previous = queryLayout
    guard changedFont || previous != layout else { return }
    let wrapChanged = previous?.wraps != layout.wraps
    let paragraphChanged = changedFont || previous?.spacing != layout.spacing
      || previous?.tabWidth != layout.tabWidth || (wrapChanged && layout.tabWidth == 0)
    let viewportChanged = wrapChanged || previous?.numbers != layout.numbers
    // 仅跟随原本在屏幕内的光标，用户滚动到别处阅读时不拉回插入点。
    let followCaret = previous != nil && (paragraphChanged || viewportChanged) && caretIsVisible
    queryLayout = layout
    assistant.dismiss()
    if changedFont {
      font = face
      typingAttributes[.font] = face
    }
    if paragraphChanged {
      let style = layout.paragraph(font: face)
      defaultParagraphStyle = style
      if let storage = textStorage, storage.length > 0 {
        storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: storage.length))
      }
      typingAttributes[.paragraphStyle] = style
    }
    if viewportChanged {
      let fixed = layout.numbers && !layout.wraps
      let margin = Design.size("editor", "gutter", 48)
      if fixed && !(scroll.verticalRulerView is EditorLineRuler) {
        let ruler = EditorLineRuler(scrollView: scroll, orientation: .verticalRuler)
        ruler.clipsToBounds = true
        ruler.ruleThickness = margin - 6
        ruler.reservedThicknessForMarkers = 0
        ruler.reservedThicknessForAccessoryView = 0
        ruler.clientView = self
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
      }
      scroll.rulersVisible = fixed
      scroll.hasHorizontalScroller = !layout.wraps
      let inset = layout.numbers ? (fixed ? 6 : margin) : 8
      // Setting the inset can trigger layout immediately. Restore a finite
      // width first, even when the view itself is already the right size.
      if layout.wraps {
        container.containerSize.width = max(1, scroll.contentSize.width - 2 * inset)
      }
      textContainerInset.width = inset
      isHorizontallyResizable = !layout.wraps
      autoresizingMask = layout.wraps ? [.width] : []
      container.widthTracksTextView = layout.wraps
      if layout.wraps {
        frame.size.width = scroll.contentSize.width
      } else {
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        container.containerSize = maxSize
      }
    }
    if previous == nil {
      highlight()
    } else if paragraphChanged || viewportChanged {
      if followCaret { scrollRangeToVisible(selectedRange()) }
      refreshVisibleLayout()
    }
    setNeedsDisplay(visibleRect, avoidAdditionalLayout: true)
  }

  var caretIsVisible: Bool {
    guard isEditable, let window, !isHiddenOrHasHiddenAncestor, selectedRange().length == 0 else { return false }
    let screen = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
    let caret = convert(window.convertFromScreen(screen), from: nil)
    return caret.height > 0 && visibleRect.intersects(caret.insetBy(dx: -1, dy: 0))
  }

  func invalidateLineRuler() {
    if isHorizontallyResizable { enclosingScrollView?.verticalRulerView?.needsDisplay = true }
  }
}

// 不换行时 TextKit 会提交整行字形。仅裁去屏幕以外的部分，实际字形、
// 颜色、选区和输入仍由原来的文本系统处理。
final class SQLLayoutManager: NSLayoutManager {
  override func drawGlyphs(forGlyphRange range: NSRange, at origin: NSPoint) {
    guard range.length > 8192, delegate == nil || delegate is SQLFolding,
      let view = textContainers.first?.textView, view.isHorizontallyResizable, !view.hasMarkedText(),
      let context = NSGraphicsContext.current, context.isDrawingToScreen
    else {
      super.drawGlyphs(forGlyphRange: range, at: origin)
      return
    }
    let clip = context.cgContext.boundingBoxOfClipPath.offsetBy(dx: -origin.x, dy: -origin.y)
      .insetBy(dx: -64, dy: 0)
    enumerateLineFragments(forGlyphRange: range) { frame, used, _, line, _ in
      let visible = line.length > 8192 && used.intersects(clip)
        ? self.horizontalGlyphs(in: line, frame: frame, used: used, viewport: clip) : nil
      let part = NSIntersectionRange(range, visible ?? line)
      if part.length > 0 { super.drawGlyphs(forGlyphRange: part, at: origin) }
    }
  }
}

extension NSLayoutManager {
  // 仅在视觉顺序与字形顺序一致时二分。混排和折叠交回 TextKit。
  func horizontalGlyphs(in line: NSRange, frame: NSRect, used: NSRect, viewport: NSRect) -> NSRange? {
    guard line.length > 0 else { return nil }
    if let delegate {
      guard let folding = delegate as? SQLFolding else { return nil }
      let chars = characterRange(forGlyphRange: line, actualGlyphRange: nil)
      if folding.regions.contains(where: { NSIntersectionRange($0, chars).length > 0 }) { return nil }
    }
    if viewport.minX <= used.minX && viewport.maxX >= used.maxX { return line }
    var levels = [UInt8](repeating: 0, count: line.length)
    guard getGlyphs(in: line, glyphs: nil, properties: nil, characterIndexes: nil,
      bidiLevels: &levels) == line.length, !levels.contains(where: { $0 != 0 }) else { return nil }
    func edge(_ x: CGFloat) -> Int {
      var low = line.location, high = NSMaxRange(line) - 1
      if x <= used.minX { return low }
      if x >= used.maxX { return high }
      while low < high {
        let mid = low + (high - low) / 2
        if frame.minX + location(forGlyphAt: mid).x < x {
          low = mid + 1
        } else {
          high = mid
        }
      }
      return low
    }
    let start = max(line.location, edge(viewport.minX) - 1)
    return NSRange(location: start, length: edge(viewport.maxX) - start + 1)
  }
}

/// 水平滚动时行号留在视口左边，垂直位置仍来自同一个文本布局管理器。
final class EditorLineRuler: NSRulerView {
  override var isFlipped: Bool { true }

  override func draw(_ rect: NSRect) {
    guard let editor = clientView as? Editor else { return }
    editor.drawLines(in: rect, ruler: self)
  }

  override func mouseDown(with event: NSEvent) {
    guard let editor = clientView as? Editor else { return }
    let location = editor.convert(event.locationInWindow, from: nil)
    editor.expandFold(at: NSPoint(x: 0, y: location.y))
  }
}
