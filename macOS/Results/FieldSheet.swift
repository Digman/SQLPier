import AppKit
import ImageIO
import UniformTypeIdentifiers

final class FieldPanel: ToolPanel {
  weak var viewer: FieldSheet?
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard let viewer, attachedSheet == nil else { return super.performKeyEquivalent(with: event) }
    let key = Chord(event)
    switch key {
    case Chord("f", .command): makeFirstResponder(viewer.search)
    case Chord("g", .command): viewer.find()
    case Chord("g", [.shift, .command]): viewer.find(backward: true)
    case Chord("s", .command): viewer.saveFile()
    case Chord("o", .command): viewer.openFile()
    case Chord("w", .command): viewer.cancel()
    case Chord("\r", .command):
      if viewer.apply.isEnabled { viewer.preview() }
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
  override func cancelOperation(_ sender: Any?) { viewer?.cancel() }

  override func close() {
    super.close()
    // 面板不复用。确认关闭后再解绑，避免 TextKit 继续保留原文和行布局。
    guard let text = viewer?.text, let layout = text.layoutManager, let storage = text.textStorage else { return }
    text.textContainer?.textView = nil
    storage.removeLayoutManager(layout)
  }
}

final class FieldSheet: NSObject, NSTextViewDelegate, NSSearchFieldDelegate {
  enum Format: Int { case text, image, hex, json }
  weak var source: QueryPane?
  private let stage: ((FieldValue) -> Bool)?
  private(set) var selection: FieldSelection
  private(set) var value: FieldValue
  private var nonNull: FieldValue
  private var format = Format.text
  private var converted: String?
  private var unicodePreview: Bool { converted == "ui.unicode_decode" }
  private var compact = false
  private var hexPage = 0
  private(set) var loading = false
  private var transfer: Progress?
  private var saving = false
  private var streamReady = false
  private var canReplaceFile: Bool {
    guard let tab = source, tab.mode == "classic.table_data" else { return false }
    let i = stage == nil ? tab.preview.table.sourceIndex(selection.column) : selection.column
    return tab.gridEditing.canReplaceFile(selection.row, i)
  }
  private let spinner = NSProgressIndicator()
  private var shownImage: NSImage?
  private var changing = false
  private var zoom: CGFloat = 0
  var dirty: Bool { value != selection.value }
  let panel = FieldPanel(
    contentRect: .init(x: 0, y: 0, width: 862, height: 492),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  let root = Panel(Design.canvas)
  private let header = Panel(Design.surface), footer = Panel(.windowBackgroundColor)
  private let icon = NSImageView()
  private let title = label("", InterfaceType.panelTitle, .semibold),
    subtitle = label("", InterfaceType.caption), status = label("", 11)
  private let summary = label("", 11, .medium), placeholder = label("", 14, .medium)
  private let mark = label("", 11, .semibold)
  let search = NSSearchField()
  // 与 JSON 着色共用 TextKit 1，避免长文本预览在 TextKit 2 中累积行片段。
  let text = NSTextView(usingTextLayoutManager: false), image = NSImageView()
  lazy var editor = scrollPane(text, horizontal: false)
  lazy var picture = scrollPane(image)
  lazy var modes = NSSegmentedControl(
    labels: [L("ui.text"), L("ui.image"), L("ui.hex"), "JSON"],
    trackingMode: .selectOne, target: self, action: #selector(switchView))
  lazy var nullButton = NSButton(
    checkboxWithTitle: "NULL", target: self, action: #selector(toggleNull))
  lazy var open = NSButton(title: L("field.insert"), target: self, action: #selector(openFile))
  lazy var save = NSButton(title: L("field.save"), target: self, action: #selector(saveFile))
  lazy var copy = NSButton(title: L("ui.copy"), target: self, action: #selector(copyVisible))
  lazy var close = NSButton(title: L("ui.close"), target: self, action: #selector(cancel))
  lazy var apply = NSButton(title: L("field.preview"), target: self, action: #selector(preview))
  lazy var options = Button("", "ellipsis.circle", tip: L("field.tools")) { [weak self] in
    self?.tools()
  }
  lazy var previous = Button("", "chevron.left", tip: L("field.columnPrev")) { [weak self] in
    self?.move(-1)
  }
  lazy var next = Button("", "chevron.right", tip: L("field.columnNext")) { [weak self] in
    self?.move(1)
  }
  lazy var up = Button("", "chevron.up", tip: L("field.previous")) { [weak self] in
    self?.find(backward: true)
  }
  lazy var down = Button("", "chevron.down", tip: L("field.next")) { [weak self] in self?.find() }
  lazy var minus = Button("", "minus.magnifyingglass", tip: L("field.zoomOut")) { [weak self] in
    self?.adjust(-1)
  }
  lazy var plus = Button("", "plus.magnifyingglass", tip: L("field.zoomIn")) { [weak self] in
    self?.adjust(1)
  }
  lazy var fit = Button("", "arrow.up.left.and.down.right", tip: L("field.fit")) { [weak self] in
    self?.adjust(0)
  }
  lazy var prevBlock = Button("", "chevron.left", tip: L("field.pagePrevious")) { [weak self] in
    self?.page(-1)
  }
  lazy var nextBlock = Button("", "chevron.right", tip: L("field.pageNext")) { [weak self] in
    self?.page(1)
  }
  private let pageNumber = label("", 11)
  let jumpToPage = field("1")

  init(_ tab: QueryPane, selection: FieldSelection, stage: ((FieldValue) -> Bool)? = nil) {
    self.stage = stage
    source = tab
    self.selection = selection
    value = selection.value
    nonNull = .text("")
    super.init()
    if stage != nil { apply.title = L("gridEdit.apply") }
    panel.contentView = root
    panel.viewer = self
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 804, height: 320)
    panel.title = L("ui.inspect_field")
    header.edges = .minYEdge
    footer.edges = .maxYEdge
    icon.contentTintColor = Design.accent
    title.lineBreakMode = .byTruncatingMiddle
    subtitle.textColor = Design.muted
    subtitle.lineBreakMode = .byTruncatingMiddle
    summary.alignment = .right
    status.textColor = Design.muted
    placeholder.textColor = .secondaryLabelColor
    placeholder.alignment = .center
    pageNumber.alignment = .center
    jumpToPage.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    jumpToPage.alignment = .right
    jumpToPage.target = self
    jumpToPage.action = #selector(jump)
    jumpToPage.cell?.sendsActionOnEndEditing = false
    jumpToPage.setAccessibilityLabel(L("large.jump"))
    jumpToPage.toolTip = L("large.jump")
    search.placeholderString = L("field.search")
    search.setAccessibilityLabel(L("field.search"))
    search.delegate = self
    search.sendsSearchStringImmediately = false
    search.sendsWholeSearchString = true
    search.target = self
    search.action = #selector(submitSearch)
    mark.alignment = .right
    mark.lineBreakMode = .byTruncatingTail
    modes.segmentStyle = .rounded
    modes.setAccessibilityLabel(L("ui.inspect_field"))
    nullButton.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
    text.delegate = self
    text.configureLiteralInput()
    text.allowsUndo = true
    text.backgroundColor = Design.canvas
    text.textColor = Design.text
    text.insertionPointColor = Design.accent
    text.textContainerInset = NSSize(width: 12, height: 12)
    text.isVerticallyResizable = true
    text.isHorizontallyResizable = false
    text.autoresizingMask = [.width]
    text.textContainer?.widthTracksTextView = true
    text.textContainer?.containerSize = .init(width: 820, height: CGFloat.greatestFiniteMagnitude)
    for scroll in [editor, picture] {
      scroll.drawsBackground = false
      scroll.borderType = .noBorder
    }
    image.imageScaling = .scaleProportionallyUpOrDown
    image.imageAlignment = .alignCenter
    for b in [open, save, copy, close, apply] { b.bezelStyle = .rounded }
    apply.useLocalKey("\r", .command)
    close.useLocalKey("\u{1b}")
    open.localHint(Chord("o", .command), title: open.title)
    save.localHint(Chord("s", .command), title: save.title)
    up.localHint(Chord("g", [.shift, .command]))
    down.localHint(Chord("g", .command))
    copy.toolTip = L("field.copyShown")
    save.toolTip = L("field.rawTip")
    header.add(icon, title, subtitle, search, up, down, mark)
    footer.add(
      previous, next, status, summary, open, save, copy, close, apply, modes, nullButton, options,
      minus, plus, fit, prevBlock, nextBlock, pageNumber, jumpToPage)
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    root.add(header, footer, editor, picture, placeholder, spinner)
    root.onResize = { [weak self] in self?.layout() }
    layout()
    reset()
    if selection.stream == nil, format == .text, selection.value.byteCount < 512,
      text.string.utf8.filter({ $0 == 10 }).count < 6
    {
      panel.setContentSize(NSSize(width: 832, height: 324))
    }
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    header.box(0, h - 56, w, 56)
    footer.box(0, 0, w, 78)
    icon.box(16, 19, 19, 19)
    title.box(43, 27, w - 408, 21)
    subtitle.box(43, 9, w - 408, 17)
    down.box(w - DialogActions.inset - 27, 14, 27, 27)
    up.box(down.frame.minX - DialogActions.iconGap - 27, 14, 27, 27)
    search.box(up.frame.minX - DialogActions.iconGap - 168, 14, 168, 27)
    centerLabel(mark, x: search.frame.minX - DialogActions.gap - 102, width: 102, on: search)
    // TextKit 1 调整换行宽度时会把首行定位到视口边缘，吞掉文首留白。
    let atTop = editor.contentView.bounds.minY == 0
    editor.box(0, 78, w, h - 134)
    picture.frame = editor.frame
    placeholder.box(20, editor.frame.midY - 14, w - 40, 30)
    spinner.box(w / 2 - 9, editor.frame.midY + 23, 18, 18)
    text.frame.size.width = editor.contentView.bounds.width
    text.minSize = NSSize(width: 0, height: editor.contentView.bounds.height)
    if atTop && editor.contentView.bounds.minY != 0 { text.scroll(.zero) }
    layoutFooter(w)
    resizeImage()
  }

  private func centerLabel(_ label: NSTextField, x: CGFloat, width: CGFloat, on control: NSView) {
    let height = ceil(label.intrinsicContentSize.height)
    label.box(x, control.frame.midY - height / 2, width, height)
  }

  private func layoutFooter(_ w: CGFloat) {
    let inset = DialogActions.inset
    let gap = DialogActions.gap
    let iconGap = DialogActions.iconGap
    previous.box(inset, 48, 24, 25)
    next.box(previous.frame.maxX + iconGap, 48, 24, 25)
    let statusX = next.frame.maxX + gap
    let streamed = selection.stream != nil
    let editable = selection.edit != nil
    let summaryWidth: CGFloat = streamed ? 171 : 207
    centerLabel(summary, x: w - inset - summaryWidth, width: summaryWidth, on: previous)
    nextBlock.box(summary.frame.minX - gap - 24, 48, 24, 25)
    centerLabel(pageNumber, x: nextBlock.frame.minX - iconGap - 58, width: 58, on: nextBlock)
    jumpToPage.box(pageNumber.frame.minX - iconGap - 53, 50, 53, 21)
    let blockX = streamed ? jumpToPage.frame.minX : pageNumber.frame.minX
    prevBlock.box(blockX - iconGap - 24, 48, 24, 25)
    plus.box(summary.frame.minX - gap - 28, 48, 28, 25)
    fit.box(plus.frame.minX - iconGap - 28, 48, 28, 25)
    minus.box(fit.frame.minX - iconGap - 28, 48, 28, 25)
    centerLabel(status, x: statusX, width: min(prevBlock.frame.minX, minus.frame.minX) - gap - statusX, on: next)

    let row = DialogActions(width: w, centerY: 26)
    let left = row.leading(streamed && open.isHidden ? [(save, 118)] : [(open, 72), (save, 88)])
    let right: CGFloat
    if streamed {
      right = row.trailing([(copy, 104), (close, 114)])
    } else if editable {
      right = row.trailing([(copy, 66), (close, 74), (apply, 100)])
    } else {
      right = row.trailing([(copy, 76), (close, 86)])
    }
    let tools = (streamed ? 0 : iconGap + 28) + (editable ? gap + 56 : 0)
    let width = min(236, right - left - 2 * gap - tools)
    let centered = floor((w - width - tools) / 2)
    let x = max(left + gap, min(centered, right - gap - width - tools))
    modes.box(x, 11, width, 30)
    options.box(modes.frame.maxX + iconGap, 12, 28, 28)
    nullButton.box(options.frame.maxX + gap, 12, 56, 28)
  }

  private func reset() {
    let original = selection.value
    value = original
    nonNull =
      original == .null ? (selection.edit?.type == .binary ? .binary(Data()) : .text("")) : original
    title.stringValue = [selection.name, selection.type].filter { !$0.isEmpty }.joined(
      separator: "   ")
    title.toolTip = title.stringValue
    subtitle.stringValue = selection.subtitle
    subtitle.toolTip = selection.subtitle
    let family = FieldIcon.type(selection.type)
    let isBinary = original.binary || selection.stream?.ref.kind == .binary
    let fallback: FieldIcon = isBinary ? .binary : selection.reference != nil ? .text : .other
    icon.image = (family == .other ? fallback : family).image
    icon.setAccessibilityLabel(selection.type)
    text.setAccessibilityLabel(selection.name)
    search.stringValue = ""
    compact = false
    converted = nil
    shownImage = nil
    hexPage = 0
    zoom = 0
    let pending = selection.stream != nil
    jumpToPage.isHidden = !pending
    streamReady = false
    open.isHidden = pending && !canReplaceFile
    open.toolTip = pending && !open.isHidden ? L("field.replaceFile") : L("field.insert")
    options.isHidden = pending
    copy.title = L(pending ? "large.blockCopy" : "ui.copy")
    search.placeholderString = L(pending ? "large.find" : "field.search")
    search.setAccessibilityLabel(search.placeholderString)
    search.localHint(Chord("f", .command), title: search.placeholderString)
    for i in 0..<modes.segmentCount {
      modes.setEnabled(!pending || i == 0 || i == 2, forSegment: i)
    }
    let canEdit = selection.edit != nil
    close.title = L(canEdit ? "ui.cancel" : "ui.close")
    close.refreshLocalHint(Chord("w", .command))
    open.isEnabled = canEdit
    apply.isHidden = !canEdit
    nullButton.isHidden = !canEdit
    nullButton.isEnabled = selection.edit?.nullable == true
    nullButton.toolTip = L(nullButton.isEnabled ? "field.nullTip" : "field.nullNo")
    layout()
    if let stream = selection.stream {
      mark.stringValue = L("large.stream")
      mark.toolTip = L("large.open")
      format = stream.ref.kind == .text ? .text : .hex
      loadBlock(stream)
    } else {
      updateContent()
    }
  }

  private func updateContent() {
    let bytes = value.data
    if value.binary, let preview = FieldSheet.imagePreview(bytes) {
      shownImage = preview
      show(.image)
    } else if value.binary {
      show(.hex)
    } else if Preferences.prettyJSON,
      let first = bytes.first(where: { ![9, 10, 13, 32].contains($0) }),
      first == 91 || first == 123, FieldCodec.validJSON(bytes)
    {
      show(.json)
    } else {
      show(.text)
    }
  }

  @objc private func switchView() {
    guard let mode = Format(rawValue: modes.selectedSegment) else { return }
    show(mode)
  }

  func show(_ requested: Format) {
    if let stream = selection.stream {
      guard !loading, requested == .text || requested == .hex else { return }
      if requested != format {
        let stride = requested == .hex ? FieldStream.textPage : FieldCodec.hexPage
        hexPage = hexPage * stride / (requested == .hex ? FieldCodec.hexPage : FieldStream.textPage)
      }
      format = requested
      loadBlock(stream)
      return
    }
    converted = nil
    format = requested
    modes.selectedSegment = requested.rawValue
    let bytes = value.data
    var content = ""
    var problem: String?
    if value != .null {
      switch format {
      case .text:
        if let string = value.readable { content = string } else { problem = L("field.utf8") }
      case .image:
        if shownImage == nil { shownImage = Self.imagePreview(bytes) }
        if shownImage == nil { problem = L("ui.image_unavailable") }
      case .hex: content = FieldCodec.dump(bytes, page: hexPage)
      case .json:
        if let formatted = FieldCodec.json(bytes, pretty: !compact) {
          content = formatted
        } else {
          content = value.readable ?? ""
          problem = L("ui.invalid_json")
        }
      }
    }
    let editable =
      selection.edit != nil && !value.binary && value != .null
      && (format == .text || format == .json)
    render(content, editable: editable, problem: problem)
  }

  func applyFont() {
    text.font =
      format == .hex ? .monospacedSystemFont(ofSize: 12, weight: .regular) : TextRole.sql.font
  }
  private func render(_ content: String, editable: Bool, problem: String?) {
    changing = true
    defer { changing = false }
    let imageMode = converted == nil && format == .image && shownImage != nil && value != .null
    picture.isHidden = !imageMode
    image.image = imageMode ? shownImage : nil
    let blank =
      (value == .null && selection.stream == nil) || (content.isEmpty && !imageMode && !editable)
    editor.isHidden = blank || imageMode
    placeholder.isHidden = !blank
    placeholder.stringValue =
      value == .null && selection.stream == nil
      ? "NULL" : (problem ?? L(value.binary ? "field.emptyBinary" : "field.empty"))
    search.isEnabled = !editor.isHidden
    up.isEnabled = search.isEnabled
    down.isEnabled = search.isEnabled
    text.isEditable = editable
    applyFont()
    text.textColor = Design.text
    text.string = content
    text.setSelectedRange(.init(location: 0, length: 0))
    undo.removeAllActions()
    text.scrollToBeginningOfDocument(nil)
    if format == .json && problem == nil && (converted == nil || unicodePreview) { tintJSON() }
    if imageMode { resizeImage() }
    refresh(problem)
  }

  private func refresh(_ problem: String? = nil) {
    if let stream = selection.stream {
      refreshStream(stream, problem: problem)
      return
    }
    let bytes = value.byteCount
    let null = value == .null
    let canEdit = selection.edit != nil && !unicodePreview
    mark.stringValue = L(canEdit ? "field.writable" : "field.read")
    mark.toolTip = L(canEdit ? "field.edit" : "field.read")
    mark.textColor = canEdit ? Design.accent : Design.muted
    nullButton.state = null ? .on : .off
    modes.isEnabled = !null && !loading
    options.isEnabled = !loading
    close.isEnabled = !loading
    nullButton.isEnabled = canEdit && !loading && selection.edit?.nullable == true
    text.isEditable =
      !loading && !null && !value.binary && canEdit && converted == nil
      && (format == .text || format == .json)
    open.isEnabled = canEdit && !loading
    save.isEnabled = !null && !loading
    copy.isEnabled = !null && !(editor.isHidden && picture.isHidden && !value.data.isEmpty)
    let changed = dirty
    let sameDecimal = changed && selection.edit?.number?.sameDecimal(value, selection.value) == true
    let tooLarge = changed && !sameDecimal && selection.edit?.fits(value) == false
    apply.isEnabled = canEdit && changed && !sameDecimal && !loading && !tooLarge
    previous.isEnabled = stage == nil && selection.column > 0 && !loading
    next.isEnabled = stage == nil && selection.column + 1 < selection.columnCount && !loading
    let paging = format == .hex && converted == nil && bytes > FieldCodec.hexPage
    for child in [prevBlock, nextBlock, pageNumber] { child.isHidden = !paging }
    for child in [minus, fit, plus] { child.isHidden = picture.isHidden }
    let pages = (bytes + FieldCodec.hexPage - 1) / FieldCodec.hexPage
    prevBlock.isEnabled = hexPage > 0
    nextBlock.isEnabled = hexPage + 1 < pages
    pageNumber.stringValue = "\(hexPage+1) / \(pages)"
    var messages = [String]()
    if changed { messages.append(L(sameDecimal ? "row.noChange" : "field.dirty")) }
    if tooLarge {
      messages.append(
        L(selection.edit?.fitsPage(value) == false ? "row.pageLimit" : "field.sqlLimit"))
    } else if let problem {
      messages.append(problem)
    } else if selection.legacy {
      messages.append(L("field.legacy"))
    } else if null {
      messages.append("NULL")
    } else if let converted {
      messages.append(L(converted) + " · " + L("field.conversion"))
    } else if value.binary {
      messages.append(L("field.binary"))
    } else {
      messages.append("UTF-8")
    }
    if bytes == 0 && !null && problem == nil {
      messages.append(L(value.binary ? "field.emptyBinary" : "field.empty"))
    }
    status.stringValue = messages.joined(separator: " · ")
    status.textColor =
      problem == nil && !tooLarge ? (changed && !sameDecimal ? Design.accent : Design.muted) : .systemRed
    status.toolTip = status.stringValue
    let count = L("field.count", ["bytes": bytes.formatted()])
    let chars =
      !null && !value.binary
      ? L("field.chars", ["count": value.raw.count.formatted()]) + " · " : ""
    summary.stringValue = null ? "" : chars + count
    summary.textColor = Design.muted
    summary.toolTip = summary.stringValue
  }

  private let undo = UndoManager()
  func undoManager(for view: NSTextView) -> UndoManager? { undo }

  func textView(
    _ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?
  ) -> Bool {
    guard !changing, let insert = replacementString else { return true }
    let before = textView.string as NSString
    if range.location == NSNotFound || NSMaxRange(range) > before.length { return false }
    let size =
      textView.string.utf8.count - before.substring(with: range).utf8.count + insert.utf8.count
    guard size <= FieldCodec.fileLimit else {
      refresh(L("field.limit"))
      return false
    }
    return true
  }

  func textDidChange(_ notification: Notification) {
    guard !changing, text.isEditable, !loading else { return }
    value = selection.value.replacing(.text(text.string))
    nonNull = value
    shownImage = nil
    hexPage = 0
    refresh()
    if format == .json { tintJSON() }
  }

  private static let tokens = try! NSRegularExpression(
    pattern: #""(?:[^"\\]|\\.)*"(\s*:)?|\b(?:true|false|null)\b|-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?"#
  )
  private func tintJSON() {
    let input = text.string as NSString
    guard let lm = text.layoutManager else { return }
    let range = NSRange(location: 0, length: input.length)
    lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
    guard input.length <= 180_000 else { return }
    Self.tokens.enumerateMatches(in: text.string, range: range) { hit, _, _ in
      guard let hit else { return }
      var span = hit.range
      let key = hit.range(at: 1)
      let color: NSColor
      if key.location != NSNotFound {
        color = Design.keyword
        span.length -= key.length
      } else if input.character(at: span.location) == 34 {
        color = Design.positive
      } else {
        color = Design.number
      }
      lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span)
    }
  }

  @objc func toggleNull() {
    guard selection.edit?.nullable == true, !loading, !unicodePreview else {
      refresh()
      return
    }
    if nullButton.state == .on {
      if value != .null { nonNull = value }
      value = .null
    } else {
      value = nonNull
    }
    hexPage = 0
    updateContent()
    if text.isEditable { panel.makeFirstResponder(text) }
  }

  func replace(_ new: FieldValue) {
    guard selection.edit != nil, new != .null || selection.edit?.nullable == true else { return }
    let candidate = selection.value.replacing(new)
    guard selection.edit?.fits(candidate) == true else {
      refresh(L(selection.edit?.fitsPage(candidate) == false ? "row.pageLimit" : "field.sqlLimit"))
      return
    }
    value = candidate
    if value != .null { nonNull = value }
    hexPage = 0
    shownImage = nil
    zoom = 0
    updateContent()
  }

  func move(_ delta: Int) {
    guard stage == nil else { return }
    guard !loading, let tab = source, selection.matches(tab),
      let target = FieldSelection(tab: tab, row: selection.row, column: selection.column + delta)
    else {
      refresh(L("field.noTarget"))
      return
    }
    guard canDiscard() else { return }
    selection = target
    reset()
    if target.previewTarget != nil {
      tab.preview.table.fieldColumn = target.column
      tab.preview.table.scrollColumnToVisible(target.column)
      return
    }
    tab.grid.anchor = (target.row, target.column)
    tab.grid.cellColumns = IndexSet(integer: target.column)
    tab.grid.scrollColumnToVisible(target.column)
    tab.grid.refreshSelection()
  }

  @objc func jump() {
    guard let stream = selection.stream, !loading else { return }
    let stride = format == .hex ? FieldCodec.hexPage : FieldStream.textPage
    let total = (stream.ref.bytes + stride - 1) / stride
    guard let n = Int(jumpToPage.stringValue), (1...total).contains(n) else {
      jumpToPage.stringValue = String(hexPage + 1)
      jumpToPage.selectText(nil)
      NSSound.beep()
      return
    }
    panel.makeFirstResponder(text)
    page(n - 1 - hexPage)
  }

  func page(_ direction: Int) {
    guard !loading else { return }
    let requested = hexPage + direction
    if let stream = selection.stream {
      let stride = format == .hex ? FieldCodec.hexPage : FieldStream.textPage
      guard requested >= 0, requested < (stream.ref.bytes + stride - 1) / stride else { return }
      hexPage = requested
      loadBlock(stream)
      return
    }
    guard requested >= 0, requested * FieldCodec.hexPage < value.data.count else { return }
    hexPage = requested
    show(.hex)
  }

  @objc func submitSearch() { find() }
  func find(backward: Bool = false) {
    let query = search.stringValue
    guard !query.isEmpty, !editor.isHidden else { return }
    let input = text.string as NSString
    let selection = text.selectedRange()
    let limit =
      backward ? min(input.length, selection.location) : min(input.length, NSMaxRange(selection))
    let first = NSRange(location: 0, length: limit)
    let last = NSRange(location: limit, length: input.length - limit)
    let opts: NSString.CompareOptions =
      backward ? [.caseInsensitive, .backwards] : [.caseInsensitive]
    for area in backward ? [first, last] : [last, first] {
      let match = input.range(of: query, options: opts, range: area)
      if match.location != NSNotFound {
        text.setSelectedRange(match)
        text.scrollRangeToVisible(match)
        text.showFindIndicator(for: match)
        refresh()
        return
      }
    }
    refresh(L("field.noMatch"))
  }

  static func imagePreview(_ data: Data, maxPixels: Int = 2048) -> NSImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let type = CGImageSourceGetType(source), let kind = UTType(type as String),
      kind.conforms(to: .image), !kind.conforms(to: .svg),
      let cg = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
  }
  private func scale(_ size: NSSize) -> CGFloat {
    let available = picture.contentView.bounds.size
    return min(
      max(1, available.width - 28) / max(1, size.width),
      max(1, available.height - 28) / max(1, size.height))
  }
  private func adjust(_ step: CGFloat) {
    guard let size = shownImage?.size else { return }
    if step == 0 {
      zoom = 0
    } else {
      zoom = max(0.03, min(8, (zoom == 0 ? scale(size) : zoom) * (step < 0 ? 0.8 : 1.25)))
    }
    resizeImage()
  }
  private func resizeImage() {
    guard !picture.isHidden, let size = shownImage?.size else { return }
    let available = picture.contentView.bounds.size
    let factor = zoom == 0 ? scale(size) : zoom
    image.frame.size = NSSize(
      width: max(available.width, size.width * factor),
      height: max(available.height, size.height * factor))
    image.imageScaling = .scaleProportionallyUpOrDown
  }

  @objc func copyVisible() {
    guard !loading else { return }
    if !picture.isHidden, let picture = shownImage {
      let board = NSPasteboard.general
      board.clearContents()
      board.writeObjects([picture])
    } else if !editor.isHidden {
      clipboard(text.string)
    } else if value != .null && value.data.isEmpty {
      clipboard("")
    }
  }

  private func tools() {
    let menu = NSMenu()
    func command(_ key: String, enabled: Bool = true, _ action: @escaping () -> Void) {
      let item = CommandItem(L(key), action)
      item.available = { enabled }
      menu.addItem(item)
    }
    command("field.copyOriginal", enabled: selection.value != .null) { [weak self] in
      if let self { clipboard(self.selection.value.raw) }
    }
    command("field.reset", enabled: dirty) { [weak self] in
      guard let self, self.canDiscard() else { return }
      self.reset()
    }
    menu.addItem(.separator())
    command("field.pretty", enabled: value != .null) { [weak self] in
      self?.compact = false
      self?.show(.json)
    }
    command("field.compact", enabled: value != .null) { [weak self] in
      self?.compact = true
      self?.show(.json)
    }
    menu.addItem(.separator())
    command("ui.unicode_decode", enabled: !value.binary && value != .null && !unicodePreview) { [weak self] in
      self?.convert("ui.unicode_decode")
    }
    for key in [
      "ui.unix_date", "ui.base64_encode", "ui.base64_decode", "ui.url_encode", "ui.url_decode",
    ] {
      command(key, enabled: value != .null) { [weak self] in self?.convert(key) }
    }
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: options)
  }

  func convert(_ key: String) {
    let raw = value.readable
    let output: String?
    let message: String
    switch key {
    case "ui.unicode_decode":
      guard !loading, !unicodePreview, !value.binary, let raw, selection.stream == nil else { return }
      // 直接使用当前 JSON 视图，保留格式化、压缩和正在编辑的内容，不重新序列化。
      let input = format == .json && converted == nil ? text.string : raw
      output = FieldCodec.decodeUnicode(input)
      message = L("field.utf8")
    case "ui.base64_encode":
      output = value.data.base64EncodedString()
      message = L("ui.invalid_base64")
    case "ui.base64_decode":
      output = raw.flatMap { Data(base64Encoded: $0) }.flatMap { String(exactBytes: $0) }
      message = L("ui.invalid_base64")
    case "ui.url_encode":
      output = raw?.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
      message = L("field.utf8")
    case "ui.url_decode":
      output = raw?.removingPercentEncoding
      message = L("field.badURL")
    default:
      output = raw.flatMap(FieldCodec.timestamp)
      message = L("field.badDate")
    }
    guard let output else {
      refresh(message)
      return
    }
    modes.selectedSegment = -1
    converted = key
    render(output, editable: false, problem: nil)
  }

  @objc func openFile() {
    guard selection.edit != nil || (streamReady && canReplaceFile), !unicodePreview, !loading,
      panel.attachedSheet == nil, canDiscard() else { return }
    let dialog = NSOpenPanel()
    dialog.canChooseDirectories = false
    dialog.canChooseFiles = true
    dialog.allowsMultipleSelection = false
    dialog.beginSheetModal(for: panel) { [weak self] response in
      guard response == .OK, let self, let url = dialog.url else { return }
      if self.canReplaceFile {
        do {
          let file = try TransferFile(url)
          if self.selection.stream != nil || file.size > FieldCodec.pageThreshold {
            try self.stageReplacement(file)
            return
          }
        } catch { self.refresh(error.localizedDescription); return }
      }
      guard self.selection.edit != nil else { self.refresh(L("field.noTarget")); return }
      let binary = self.selection.edit?.type == .binary || self.selection.value.binary
      self.loading = true
      self.refresh()
      DispatchQueue.global(qos: .userInitiated).async {
        let result = Result { try FieldCodec.load(url, asBinary: binary) }
        DispatchQueue.main.async {
          self.loading = false
          do { self.replace(try result.get()) } catch { self.refresh(error.localizedDescription) }
        }
      }
    }
  }

  func stageReplacement(_ file: TransferFile) throws {
    guard !loading, canReplaceFile, let tab = source, tab.fieldSheet === self,
      tab.requestNumber == selection.request, tab.generation == selection.generation,
      tab.workspace?.current === tab, tab.workspace?.owner?.active === tab.workspace,
      stage != nil || (streamReady && selection.matches(tab)) else { throw PierError(L("field.noTarget")) }
    let i = stage == nil ? tab.preview.table.sourceIndex(selection.column) : selection.column
    try tab.gridEditing.stageFile(file, row: selection.row, column: i)
    panel.finishTool(.OK)
  }

  @objc func saveFile() {
    guard value != .null || selection.stream != nil, !loading, panel.attachedSheet == nil else {
      return
    }
    let dialog = NSSavePanel()
    let name = selection.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(
      of: ":", with: "-")
    let ext =
      (selection.stream.map { $0.ref.kind != .text } ?? value.binary)
      ? "bin" : format == .json ? "json" : "txt"
    dialog.nameFieldStringValue = String(name.prefix(64)) + "." + ext
    let data = value.data
    dialog.beginSheetModal(for: panel) { [weak self] response in
      guard response == .OK, let self, let url = dialog.url else { return }
      if let stream = self.selection.stream {
        self.saveStream(stream, to: url)
        return
      }
      let output: AtomicOutput
      do { output = try AtomicOutput(url) } catch {
        self.refresh(error.localizedDescription)
        return
      }
      self.loading = true
      self.refresh()
      DispatchQueue.global(qos: .userInitiated).async {
        let result = Result {
          try output.save(progress: Progress(totalUnitCount: 1)) { try $0.write(contentsOf: data) }
        }
        DispatchQueue.main.async {
          self.loading = false
          do {
            try result.get()
            self.refresh()
          } catch { self.refresh(error.localizedDescription) }
        }
      }
    }
  }

  private func canDiscard() -> Bool {
    !dirty || alert(L("field.discard"), confirm: L("field.remove"))
  }

  @objc func cancel() {
    if let progress = transfer {
      progress.cancel()
      if saving { return }
      transfer = nil
      loading = false
      spinner.stopAnimation(nil)
    }
    guard !loading, panel.attachedSheet == nil, canDiscard() else { return }
    panel.finishTool()
  }
  @objc func preview() {
    guard !loading, !unicodePreview, dirty, let change = selection.edit, let tab = source,
      panel.presented, panel.attachedSheet == nil
    else { return }
    guard tab.workspace?.current === tab, tab.workspace?.owner?.active === tab.workspace else {
      refresh(L("field.noTarget"))
      return
    }
    if let stage {
      if change.type == .json, value != .null, !FieldCodec.validJSON(value.data) {
        refresh(L("ui.invalid_json"))
      } else if stage(value) {
        panel.finishTool(.OK)
      } else {
        refresh(L("field.noTarget"))
      }
      return
    }
    guard selection.matches(tab) else {
      refresh(L("field.noTarget"))
      return
    }
    guard let sql = change.statement(value) else {
      refresh(L(change.type == .json ? "ui.invalid_json" : "field.invalid"))
      return
    }
    panel.finishTool(.OK)
    tab.workspace?.newTab(sql: sql, title: L("ui.change_preview"), draft: true)
  }
}

extension FieldSheet {
  /// Small fields rejoin the normal editor once loaded. Above its file limit
  /// only one preview block is retained, and Save always streams the original.
  private func loadBlock(_ stream: FieldStream) {
    let full = stream.ref.bytes <= FieldCodec.pageThreshold
    let page = hexPage
    let hex = format == .hex
    let token = Progress(totalUnitCount: Int64(stream.ref.bytes))
    transfer = token
    loading = true
    modes.selectedSegment = format.rawValue
    render("", editable: false, problem: L("large.read"))
    spinner.startAnimation(nil)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { () throws -> Any in
        if full { return try stream.value(progress: token) }
        return try stream.preview(page: page, hex: hex, progress: token)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.transfer === token else { return }
        self.spinner.stopAnimation(nil)
        self.transfer = nil
        self.loading = false
        do {
          guard let tab = self.source, self.selection.matches(tab) else {
            throw PierError(L("field.noTarget"))
          }
          let output = try result.get()
          if full {
            guard
              let selected = FieldSelection(
                tab: tab, row: self.selection.row, column: self.selection.column, resolved: output)
            else { throw PierError(L("field.noTarget")) }
            self.selection = selected
            self.reset()
          } else if let content = output as? String {
            self.streamReady = true
            self.render(content, editable: false, problem: nil)
          }
        } catch {
          self.render("", editable: false, problem: error.localizedDescription)
        }
      }
    }
  }

  private func refreshStream(_ stream: FieldStream, problem: String?) {
    let bytes = stream.ref.bytes
    let stride = format == .hex ? FieldCodec.hexPage : FieldStream.textPage
    let pages = (bytes + stride - 1) / stride
    let paged = bytes > FieldCodec.pageThreshold
    for child in [prevBlock, nextBlock, pageNumber] { child.isHidden = !paged }
    for child in [minus, fit, plus] { child.isHidden = true }
    previous.isEnabled = !loading && selection.column > 0
    next.isEnabled = !loading && selection.column + 1 < selection.columnCount
    prevBlock.isEnabled = !loading && hexPage > 0
    nextBlock.isEnabled = !loading && hexPage + 1 < pages
    pageNumber.stringValue = "/ \(pages)"
    jumpToPage.isHidden = !paged
    jumpToPage.isEnabled = !loading
    jumpToPage.stringValue = String(hexPage + 1)
    let lower = hexPage * stride
    pageNumber.toolTip = "\(lower.formatted()) – \((min(lower + stride, bytes) - 1).formatted())"
    modes.isEnabled = !loading && paged
    open.isEnabled = streamReady && !loading && canReplaceFile
    close.isEnabled = true
    close.title = L(saving ? "large.stop" : "ui.close")
    close.refreshLocalHint(Chord("w", .command))
    copy.isEnabled = !loading && !editor.isHidden
    save.isEnabled = !loading
    summary.stringValue = L("field.count", ["bytes": bytes.formatted()])
    summary.toolTip = summary.stringValue
    summary.textColor = Design.muted
    status.stringValue =
      loading ? L(saving ? "large.save" : "large.read") : problem ?? L("large.page")
    status.toolTip = status.stringValue
    status.textColor = problem != nil && !loading ? .systemRed : Design.muted
  }

  func saveStream(_ stream: FieldStream, to url: URL) {
    guard !loading, let current = selection.stream, current.source == stream.source,
      current.ref == stream.ref
    else { return }
    let output: AtomicOutput
    do { output = try AtomicOutput(url) } catch {
      refresh(error.localizedDescription)
      return
    }
    let progress = Progress(totalUnitCount: Int64(stream.ref.bytes))
    transfer = progress
    saving = true
    loading = true
    refresh()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try stream.save(to: output, progress: progress) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.transfer === progress else { return }
        self.loading = false
        self.saving = false
        self.transfer = nil
        self.refresh()
        do {
          try result.get()
          self.status.stringValue = L("large.saved")
        } catch is CancellationError {
          self.status.stringValue = L("large.cancelled")
        } catch {
          self.refresh(error.localizedDescription)
        }
        self.status.toolTip = self.status.stringValue
      }
    }
  }
}
