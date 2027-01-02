import AppKit

/// Modeless tools belong to the opening window. Never route a command to the
/// last active tab by looking up the key window when a tool finishes.
class ToolPanel: NSPanel, NSWindowDelegate {
  private(set) weak var host: MainWindow?
  private(set) weak var source: QueryPane?
  private(set) var controller: AnyObject?
  private var progress: NSVisualEffectView?
  private(set) var surface: WorkSurface?
  private(set) var workKind: WorkToolKind?
  weak var preferredFocus: NSView?
  var workTitle: String?
  var draftSQL: (() -> String)?
  var unfinishedDraft: (() -> Bool)?
  var closeForm: (() -> ToolCloseState)?
  private(set) var sourceDatabase: String?
  /// A close must account for input the SQL preview cannot reproduce.
  /// An in-flight operation or uncertain receipt must never become a new draft.
  var needsDraftReview: Bool {
    guard !submitting && !showingReceipt, let unfinishedDraft else { return false }
    return unfinishedDraft() || (draftSQL?().utf8.count ?? 0) > WorkPage.recentBytes
  }
  var skipsDraftChanges: Bool {
    if let structure = controller as? Structure {
      return structure.hasInlineChanges || structure.tableOptions?.dirty == true
        || structure.activeCell != nil || structure.panel.toolContent !== structure.root
    }
    if let definition = controller as? ObjectDefinitionSheet {
      return definition.dirty && (draftSQL?() ?? "").isEmpty
    }
    return unfinishedDraft?() == true || (draftSQL != nil && (showingReceipt || submitting))
  }
  var pageTitle: String { workTitle ?? title }
  var visibleWindow: NSWindow? { surface == nil ? self : surface?.window }
  private(set) var initialEditor: ToolCloseState.Editor?
  var toolContent: NSView? {
    get { surface?.documentView ?? contentView }
    set {
      if let structure = controller as? Structure, newValue !== toolContent {
        initialEditor = structure.closeEditor
      }
      if let surface {
        surface.replace(newValue)
        refreshSaveHint()
      } else { contentView = newValue }
    }
  }
  var canSaveWorkPage: Bool {
    guard !submitting, !showingReceipt, let button = pageSaveButton else { return false }
    return button.isEnabled && !button.isHiddenOrHasHiddenAncestor
  }
  weak var preferredSave: NSButton? { didSet { refreshSaveHint() } }
  private weak var hintedSave: NSButton?
  func refreshSaveHint() {
    let button = surface != nil && !showingReceipt ? pageSaveButton : nil
    if hintedSave !== button {
      if let previous = hintedSave { Shortcuts.shared.hints.unwatch(previous) }
      hintedSave = button
    }
    if let button {
      Shortcuts.shared.hints.watch(button, title: button.title, ids: ["ui.save_sql_2"])
    }
  }
  private var pageSaveButton: NSButton? {
    if let preferredSave { return preferredSave }
    if let designer = controller as? TableDesigner {
      return designer.editingIndex?.apply ?? designer.editingRelation?.apply ?? designer.apply
    }
    guard let structure = controller as? Structure else { return nil }
    if let button = structure.columnDesigner?.apply { return button }
    if let button = structure.indexDesigner?.apply { return button }
    if let button = structure.foreignEditor?.apply { return button }
    if structure.page == 5 { return structure.tableOptions?.apply }
    return structure.saveColumns
  }
  func saveWorkPage() {
    guard source?.workspace?.activeTool === self, canSaveWorkPage else { return }
    pageSaveButton?.performClick(nil)
  }

  @discardableResult func focus(_ view: NSView?) -> Bool {
    preferredFocus = view
    guard let target = visibleWindow, view == nil || view?.window === target else { return false }
    return target.makeFirstResponder(view)
  }

  func displayTool() {
    if surface != nil { source?.workspace?.showTool(self) }
    else {
      if isMiniaturized { deminiaturize(nil) }
      makeKeyAndOrderFront(nil)
    }
  }

  func detachFromPage() {
    guard let surface, !submitting, let ws = source?.workspace,
      let view = surface.documentView, let owner = host, let window = owner.window,
      window.attachedSheet == nil else { return }
    ws.removeTool(self)
    surface.documentView = nil
    self.surface = nil
    (controller as? Structure)?.saveColumns.useLocalKey("s", .command)
    refreshSaveHint()
    contentView = view
    showWindow(in: window, owner: owner)
    focus(preferredFocus)
  }
  private(set) var submitting = false

  /// Detached tools retain their original session. Embedded forms can submit
  /// only while their own page is selected, even when another page shares it.
  func canSubmit(in ws: Workspace) -> Bool {
    guard presented, host === ws.owner, let source, source === ws.current,
      source.workspace === ws, !showingReceipt, !submitting else { return false }
    return surface == nil || ws.activeTool === self
  }

  func setSubmitting(_ message: String?) {
    guard let contentView = toolContent, submitting != (message != nil) else { return }
    submitting = message != nil
    if submitting { focus(nil) }
    if let structure = controller as? Structure {
      structure.setWriteProgress(message, in: contentView)
    } else if let message {
      let veil = NSVisualEffectView(frame: contentView.bounds)
      veil.autoresizingMask = [.width, .height]
      veil.material = .windowBackground
      veil.blendingMode = .withinWindow
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      let description = label(message, InterfaceType.body, .medium)
      let line = NSStackView(views: [spinner, description])
      line.spacing = DialogActions.gap
      line.translatesAutoresizingMaskIntoConstraints = false
      veil.addSubview(line)
      NSLayoutConstraint.activate([
        line.centerXAnchor.constraint(equalTo: veil.centerXAnchor),
        line.centerYAnchor.constraint(equalTo: veil.centerYAnchor),
        line.widthAnchor.constraint(lessThanOrEqualTo: veil.widthAnchor, constant: -32),
      ])
      contentView.addSubview(veil)
      progress = veil
    } else {
      progress?.removeFromSuperview()
      progress = nil
    }
    standardWindowButton(.closeButton)?.isEnabled = !submitting
  }

  override func sendEvent(_ event: NSEvent) {
    if submitting, event.type == .keyDown { return }
    super.sendEvent(event)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if submitting { return false }
    return super.performKeyEquivalent(with: event)
  }
  private var requestClose: (() -> Void)?
  private var completion: ((NSApplication.ModalResponse) -> Void)?
  var presented: Bool { host != nil || sheetParent != nil }
  private(set) var showingReceipt = false

  /// A final, uncertain result has no submit action. Keep the exact statement
  /// selectable until the user is done checking it against the server.
  func showReceipt(_ detail: String, sql: String) {
    guard presented, !showingReceipt else { return }
    setSubmitting(nil)
    showingReceipt = true
    let body = Panel(Design.canvas)
    let title = label(L("ui.outcome_unknown_verify_state"), InterfaceType.panelTitle, .semibold)
    let text = NSTextView()
    text.isEditable = false
    text.isSelectable = true
    text.isRichText = false
    text.font = TextRole.sql.font
    text.textColor = Design.text
    text.backgroundColor = Design.chrome
    text.textContainerInset = NSSize(width: 9, height: 9)
    text.string = detail + "\n\n" + sql
    text.setAccessibilityLabel(title.stringValue)
    text.autoresizingMask = [.width]
    text.textContainer?.widthTracksTextView = true
    let scroll = scrollPane(text, horizontal: false)
    let copy = Button(L("ctx.copySQL"), "doc.on.doc") { clipboard(sql) }
    let close = NSButton(title: L("ui.close"), target: self, action: #selector(closeReceipt))
    close.useLocalKey("\u{1b}")
    body.add(title, scroll, copy, close)
    body.onResize = { [weak body] in
      guard let size = body?.bounds.size else { return }
      let inset = DialogActions.inset
      title.box(inset, size.height - 37, size.width - 2 * inset, 22)
      scroll.box(inset, 56, size.width - 2 * inset, max(1, size.height - 102))
      text.frame.size.width = scroll.contentSize.width
      DialogActions(width: size.width, centerY: 28).trailing([(copy, 134), (close, 96)])
    }
    requestClose = { [weak self] in self?.finishTool() }
    toolContent = body
    body.onResize?()
    text.scrollToBeginningOfDocument(nil)
    focus(text)
  }

  @objc private func closeReceipt() { finishTool() }

  func present(
    in owner: MainWindow, for tab: QueryPane? = nil, retaining controller: AnyObject,
    page: WorkToolKind? = nil, cancel: @escaping () -> Void,
    finished: @escaping (NSApplication.ModalResponse) -> Void = { _ in }
  ) {
    guard host == nil, sheetParent == nil, let window = owner.window else { return }
    host = owner
    source = tab ?? (page == nil ? nil : owner.tab)
    sourceDatabase = source?.dbName
    self.controller = controller
    requestClose = cancel
    completion = finished
    owner.toolsOpen.append(self)
    isReleasedWhenClosed = false
    isFloatingPanel = false
    hidesOnDeactivate = false
    tabbingMode = .disallowed
    styleMask.insert(.closable)
    if styleMask.contains(.resizable) { styleMask.insert(.miniaturizable) }
    isMovable = true
    if delegate == nil { delegate = self }
    if title.hasSuffix("…") { title.removeLast() }
    if let page, let tab = source, let ws = tab.workspace, ws.owner === owner,
      ws.page(for: tab) != nil, let root = contentView {
      workKind = page
      let size = root.frame.size
      let minimum = styleMask.contains(.resizable) ? contentMinSize : size
      preferredFocus = initialFirstResponder
      contentView = nil
      let view = WorkSurface(minimum: minimum, initial: size)
      view.replace(root)
      surface = view
      // An embedded structure editor follows the main menu's configurable Save command.
      (controller as? Structure)?.saveColumns.useLocalKey("")
      refreshSaveHint()
      ws.installTool(self, on: tab)
      return
    }
    showWindow(in: window, owner: owner)
  }

  private func showWindow(in window: NSWindow, owner: MainWindow) {
    let visible = window.screen?.visibleFrame ?? window.frame
    var rect = frame
    rect.size.width = min(rect.width, visible.width)
    rect.size.height = min(rect.height, visible.height)
    let offset = CGFloat((owner.toolsOpen.count - 1) % 5) * 20
    rect.origin.x = (window.frame.midX - rect.width / 2 + offset).rounded()
    rect.origin.y = (window.frame.midY - rect.height / 2 - offset).rounded()
    rect.origin.x = max(visible.minX, min(visible.maxX - rect.width, rect.minX))
    rect.origin.y = max(visible.minY, min(visible.maxY - rect.height, rect.minY))
    setFrame(rect, display: false)
    #if SQLPIER_UI_TESTS
      if previewFolder != nil && (NSApp.delegate as? App)?.backgroundTests == true {
        alphaValue = 0
        ignoresMouseEvents = true
      }
    #endif
    makeKeyAndOrderFront(nil)
  }

  override func cancelOperation(_ sender: Any?) {
    guard !submitting else { return }
    if let requestClose { requestClose() } else { super.cancelOperation(sender) }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard let requestClose else { return true }
    if !submitting && attachedSheet == nil { requestClose() }
    return false
  }

  func finishTool(_ result: NSApplication.ModalResponse = .cancel) {
    guard !submitting else { return }
    if let parent = sheetParent {
      parent.endSheet(self, returnCode: result)
      return
    }
    guard let owner = host, attachedSheet == nil else { return }
    if result == .cancel, !showingReceipt {
      if needsDraftReview {
        guard CompactAlert(
          L("work.discardForm"), L("work.cannotReopen"), confirm: L("close.discard"),
          destructive: true
        ).run(), host === owner, !submitting else { return }
      } else if draftSQL != nil, let source, let ws = source.workspace {
        // A detached tool no longer has a page in the strip.
        let page = ws.workPages.first(where: { $0.panel === self }) ?? WorkPage(source, panel: self)
        ws.remember(page)
      }
    }
    releaseTool(owner, result: result, redisplay: true)
  }

  /// 仅在整批确认且复核后调用。取消回调负责解绑，不触发业务提交，也不切换到源页发起新读取。
  func closeReviewed() {
    guard let owner = host else { return }
    (controller as? Structure)?.invalidateReads()
    (controller as? TransferPage)?.releaseSource()
    releaseTool(owner, result: .cancel, redisplay: false)
  }

  private func releaseTool(_ owner: MainWindow, result: NSApplication.ModalResponse, redisplay: Bool) {
    let callback = completion
    let keepAlive = controller
    requestClose = nil
    completion = nil
    closeForm = nil
    controller = nil
    if surface != nil {
      source?.workspace?.removeTool(self, redisplay: redisplay)
      surface = nil
    }
    source = nil
    host = nil
    owner.toolsOpen.removeAll { $0 === self }
    close()
    withExtendedLifetime(keepAlive) { callback?(result) }
  }
}

extension MainWindow {
  /// A detached tool can outlive a selection, but never its source.
  func mayReleaseTools(only tabs: [QueryPane], excluding tools: [ToolPanel] = [], focus: Bool = true) -> Bool {
    guard let tool = toolsOpen.first(where: { panel in
      !tools.contains(where: { $0 === panel }) && tabs.contains(where: { $0 === panel.source })
    }) else { return true }
    if focus { tool.displayTool() }
    if tool.needsDraftReview {
      notice(L("work.finishForm"), L("work.cannotReopen"))
    } else {
      let key = tool.submitting ? "close.toolBusy" : "close.toolOpen"
      notice(L(key, ["name": tool.pageTitle]))
    }
    return false
  }
}
/// Scroll only if the page cannot fit its controls. The original content
/// remains alive across tab switches and on detachment into a native window.
final class WorkSurface: NSScrollView {
  let minimum: NSSize
  private var needsTop = true
  init(minimum: NSSize, initial: NSSize) {
    self.minimum = NSSize(
      width: minimum.width > 0 ? minimum.width : min(580, initial.width),
      height: minimum.height > 0 ? minimum.height : min(380, initial.height))
    super.init(frame: NSRect(origin: .zero, size: initial))
    hasVerticalScroller = true
    hasHorizontalScroller = true
    autohidesScrollers = true
    scrollerStyle = .overlay
    borderType = .noBorder
    backgroundColor = Design.canvas
  }
  required init?(coder: NSCoder) { fatalError() }

  func replace(_ view: NSView?) {
    documentView = view
    needsTop = true
    adjust()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    adjust()
  }
  private func adjust() {
    guard let view = documentView else { return }
    let size = contentSize
    let target = NSSize(width: max(minimum.width, size.width), height: max(minimum.height, size.height))
    if view.frame.size != target { view.setFrameSize(target) }
    if needsTop, size.height > 0 {
      needsTop = false
      contentView.scroll(to: NSPoint(x: 0, y: view.isFlipped ? 0 : max(0, target.height - size.height)))
      reflectScrolledClipView(contentView)
    }
  }
}

extension Workspace {
  /// Pages opened by a command always retain that command's original session.
  @discardableResult func openPage(
    _ kind: WorkToolKind, title: String, content: NSView, retaining controller: AnyObject,
    cancel: (() -> Void)? = nil
  ) -> ToolPanel? {
    guard let owner, owner.active === self, let tab = current, let window,
      window.attachedSheet == nil else { return nil }
    let panel = ToolPanel(
      contentRect: NSRect(origin: .zero, size: content.frame.size),
      styleMask: [.resizable, .titled], backing: .buffered, defer: false)
    panel.contentMinSize = NSSize(
      width: min(780, max(440, content.frame.width)), height: min(420, max(240, content.frame.height)))
    panel.contentView = content
    panel.title = title
    panel.present(in: owner, for: tab, retaining: controller, page: kind, cancel: { [weak panel] in
      if let cancel { cancel() } else { panel?.finishTool() }
    })
    return panel
  }
}
