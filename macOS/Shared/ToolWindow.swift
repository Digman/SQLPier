import AppKit

/// Modeless tools belong to the opening window. Never route a command to the
/// last active tab by looking up the key window when a tool finishes.
class ToolPanel: NSPanel, NSWindowDelegate {
  private(set) weak var host: MainWindow?
  private(set) weak var source: QueryPane?
  private(set) var controller: AnyObject?
  private var progress: NSVisualEffectView?
  var submitting: Bool { progress != nil }

  func setSubmitting(_ message: String?) {
    guard let contentView else { return }
    if let message {
      guard !submitting else { return }
      makeFirstResponder(nil)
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
    close.keyEquivalent = "\u{1b}"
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
    contentView = body
    body.onResize?()
    text.scrollToBeginningOfDocument(nil)
    makeFirstResponder(text)
  }

  @objc private func closeReceipt() { finishTool() }

  func present(
    in owner: MainWindow, for tab: QueryPane? = nil, retaining controller: AnyObject,
    cancel: @escaping () -> Void,
    finished: @escaping (NSApplication.ModalResponse) -> Void = { _ in }
  ) {
    guard host == nil, sheetParent == nil, let window = owner.window else { return }
    host = owner
    source = tab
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
    let callback = completion
    let keepAlive = controller
    requestClose = nil
    completion = nil
    controller = nil
    source = nil
    host = nil
    owner.toolsOpen.removeAll { $0 === self }
    close()
    withExtendedLifetime(keepAlive) { callback?(result) }
  }
}

extension MainWindow {
  /// A detached tool can outlive a selection, but never its source.
  func mayReleaseTools(for items: [Workspace], only tabs: [QueryPane]?) -> Bool {
    let closingWindow = tabs == nil && items.count == workspaces.count
    let affected = tabs ?? items.flatMap(\.tabs)
    guard
      let tool = toolsOpen.first(where: { panel in
        if closingWindow { return true }
        if let source = panel.source { return affected.contains(where: { $0 === source }) }
        return tabs == nil && panel === comparison?.panel
      })
    else { return true }
    if tool.isMiniaturized { tool.deminiaturize(nil) }
    tool.makeKeyAndOrderFront(nil)
    return false
  }
}
