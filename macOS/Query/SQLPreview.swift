import AppKit

/// 显示属性不进入草稿或复制内容。原始 DDL 按视口着色，其他长预览仍使用纯文本。
final class SQLPreview: NSTextView {
  static let highlightLimit = 64 << 10
  private var dialect = SQLDialect(lite: false)
  private var lines = SQLTextIndex()
  private var painted: NSRange?
  private var refreshTimer: Timer?
  var refreshPending: Bool { refreshTimer != nil }

  private var originalDDL = false

  convenience init() {
    self.init(frame: .zero)
    isEditable = false
    isSelectable = true
    textColor = Design.text
  }

  func showSQL(_ sql: String, lite: Bool, version: String = "", originalDDL: Bool = false) {
    let next = SQLDialect(lite: lite, serverVersion: version)
    guard dialect != next || self.originalDDL != originalDDL || !string.utf8.elementsEqual(sql.utf8) else { return }
    dialect = next
    self.originalDDL = originalDDL
    if painted != nil, let storage = textStorage {
      layoutManager?.removeTemporaryAttribute(.foregroundColor,
        forCharacterRange: NSRange(location: 0, length: storage.length))
    }
    painted = nil
    string = sql
    // 直接打开 DDL 时文本可能先于视口完成布局。先绘制有界首段，不等待滚动事件。
    if originalDDL, let storage = textStorage, storage.length > 0, let lm = layoutManager {
      setSelectedRange(NSRange(location: 0, length: 0))
      scrollToBeginningOfDocument(nil)
      paint(NSRange(location: 0, length: min(storage.length, 4096)), storage, lm)
    }
  }

  /// 连续输入先撤掉失效的 SQL，只有最后一次编辑生成预览。显式刷新和保存不等定时器。
  func deferRefresh(_ refresh: @escaping () -> Void) {
    cancelRefresh()
    if !string.isEmpty { showSQL("", lite: dialect.lite) }
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] timer in
      guard let self, self.refreshTimer === timer else { return }
      self.refreshTimer = nil
      refresh()
    }
  }

  func cancelRefresh() {
    refreshTimer?.invalidate()
    refreshTimer = nil
  }

  override func viewWillDraw() {
    super.viewWillDraw()
    guard !isHiddenOrHasHiddenAncestor, let storage = textStorage,
      storage.length > 0, originalDDL || storage.length <= Self.highlightLimit, !visibleRect.isEmpty,
      let lm = layoutManager, let container = textContainer else { return }
    let visible = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
    let glyphs = lm.glyphRange(forBoundingRect: visible, in: container)
    let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    guard chars.location != NSNotFound, chars.length > 0 else { return }
    paint(chars, storage, lm)
  }

  private func paint(_ chars: NSRange, _ storage: NSTextStorage, _ lm: NSLayoutManager) {
    if let painted, NSIntersectionRange(painted, chars) == chars { return }
    let source = storage.mutableString
    if painted == nil { lines.reset(source, lite: dialect.lite, indexLines: !originalDDL) }
    var start = max(lines.starts[lines.line(at: chars.location)], chars.location - 1024)
    if originalDDL { start = SQLTextIndex.safeStart(in: source, before: start) }
    let end = min(source.length, NSMaxRange(chars) + 256)
    let area = NSRange(location: start, length: end - start)
    if originalDDL, let previous = painted {
      lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: previous)
    }
    painted = area
    SQLLex.color(source, in: area, from: lines.mode(in: source, at: start),
      words: SQLVocabulary.shared(dialect), layout: lm)
  }
}
