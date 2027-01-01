import AppKit

/// Keep the drag local to this tab strip. Nothing is written to the pasteboard.
/// The first mouse-up commits the move. Escape cancels without changing selection.
final class WorkPageButton: Button {
  weak var workspace: Workspace?
  weak var page: WorkPage?
  private(set) var indicator: NSProgressIndicator?
  private var delay: DispatchWorkItem?
  override var replacesIcon: Bool { indicator != nil }

  func showActivity(at deadline: DispatchTime?) {
    guard let deadline else {
      delay?.cancel()
      delay = nil
      if let indicator {
        indicator.stopAnimation(nil)
        indicator.removeFromSuperview()
        self.indicator = nil
        needsDisplay = true
      }
      return
    }
    guard indicator == nil, delay == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.delay = nil
      guard self.page?.tab.tabButton === self else { return }
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.isIndeterminate = true
      spinner.setAccessibilityLabel(L("ui.loading_2"))
      self.indicator = spinner
      self.addSubview(spinner)
      self.needsLayout = true
      self.needsDisplay = true
      spinner.startAnimation(nil)
    }
    delay = work
    DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
  }

  override func layout() {
    super.layout()
    guard let indicator else { return }
    let width = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 12)]).width
    indicator.box(iconInset(for: width), round(bounds.midY - 8), 16, 16)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return indicator != nil && hit === indicator ? self : hit
  }

  override func viewWillMove(toSuperview newSuperview: NSView?) {
    if newSuperview == nil { showActivity(at: nil) }
    super.viewWillMove(toSuperview: newSuperview)
  }

  override func mouseDown(with event: NSEvent) {
    guard let workspace, let page, let window, let document = workspace.strip.documentView,
      isEnabled, event.buttonNumber == 0 else { super.mouseDown(with: event); return }
    let origin = event.locationInWindow
    let indicator = Panel(Design.accent)
    var dragging = false
    var insertion: Int?
    isHighlighted = true
    defer {
      isHighlighted = false
      indicator.removeFromSuperview()
    }
    while let step = NSApp.nextEvent(
      matching: [.leftMouseUp, .leftMouseDragged, .keyDown], until: .distantFuture,
      inMode: .eventTracking, dequeue: true)
    {
      guard step.type != .keyDown, step.window === window,
        let start = workspace.workPages.firstIndex(where: { $0 === page }) else { return }
      let point = step.locationInWindow
      if abs(point.x - origin.x) + abs(point.y - origin.y) > 4 { dragging = true }
      if dragging {
        let location = document.convert(point, from: nil)
        let buttons = document.subviews.compactMap { $0 as? WorkPageButton }
        let slot = buttons.firstIndex(where: { location.x < $0.frame.midX }) ?? buttons.count
        if document.bounds.insetBy(dx: -10, dy: -18).contains(location) {
          insertion = PageOrder.destination(
            slot > start ? slot - 1 : slot, pinned: page.pinned,
            pinnedCount: workspace.workPages.prefix(while: { $0.pinned }).count,
            count: buttons.count)
          if let target = insertion, buttons.indices.contains(target) {
            let frame = buttons[target].frame
            if indicator.superview == nil { document.addSubview(indicator) }
            indicator.box(target > start ? frame.maxX - 1 : frame.minX, 3, 2, frame.height - 6)
            indicator.scrollToVisible(indicator.bounds.insetBy(dx: -14, dy: 0))
          }
        } else {
          insertion = nil
          indicator.removeFromSuperview()
        }
      }
      guard step.type == .leftMouseUp else { continue }
      if !dragging {
        if bounds.contains(convert(point, from: nil)) {
          workspace.display(page)
          if event.clickCount == 2 { workspace.renameWorkPage() }
        }
      } else if let insertion {
        workspace.move(page, to: insertion)
      } else if !window.frame.contains(window.convertPoint(toScreen: point)) {
        workspace.display(page)
        workspace.detachPage()
      }
      return
    }
  }
}

extension Workspace {
  func renameWorkPage() {
    guard let panel = activeTool else { renameTab(); return }
    guard let content = strip.documentView,
      let button = content.subviews.compactMap({ $0 as? WorkPageButton })
        .first(where: { $0.page?.panel === panel }) else { return }
    InlineName.begin(in: button, value: panel.pageTitle, title: L("menu.rename"), font: button.font) {
      [weak self, weak panel] value in
      guard let self, let panel, activeTool === panel else { return }
      panel.workTitle = value
      refreshPageStrip()
    }
  }

  func pageMenu(_ page: WorkPage) -> NSMenu {
    let menu = NSMenu()
    guard let position = workPages.firstIndex(where: { $0 === page }) else { return menu }

    func action(_ key: String, _ symbol: String, _ enabled: Bool = true, in group: NSMenu? = nil,
                _ run: @escaping (Workspace, WorkPage) -> Void) {
      (group ?? menu).entry(key, symbol, enabled) { [weak self, weak page] in
        guard let self, let page, self.workPages.indices.contains(position),
          self.workPages[position] === page else { return }
        self.display(page)
        guard self.selectedPage === page else { return }
        run(self, page)
      }
    }
    action("ui.new_query", "plus") { ws, _ in ws.newTab() }
    if page.panel == nil {
      action("ctx.duplicate", "plus.square.on.square") { ws, item in
        if item.tab.isTablePage, let shape = item.tab.browserShape {
          ws.openTable(shape)
        } else {
          ws.newTab(sql: item.tab.editor.string, title: item.tab.caption + " 2", draft: true)
        }
      }
    }
    action("menu.rename", "pencil") { ws, _ in ws.renameWorkPage() }
    if page.tab.isTablePage, page.panel == nil {
      action("structure.open", "list.bullet.rectangle") { ws, item in
        if let shape = item.tab.browserShape { ws.presentStructure(shape) }
      }
      let shape = page.tab.browserShape
      action(shape?.view == true ? "object.copy" : "structure.copy", "doc.on.doc") { ws, item in
        guard let shape, let current = item.tab.browserShape, current.view == shape.view,
          SQL.sameName(current.target, shape.target) else { return }
        ws.copyDefinition(browser: true)
      }
      action("work.tableResult", "chevron.left.forwardslash.chevron.right") { ws, item in
        if let shape = item.tab.browserShape { ws.openTableResult(shape) }
      }
    } else if page.panel == nil {
      action("ui.save_sql", "square.and.arrow.down") { ws, item in ws.owner?.saveSQL(item.tab) }
      action("ctx.copySQL", "doc.on.doc") { _, item in clipboard(item.tab.editor.string) }
    }
    menu.divide()
    action(page.pinned ? "work.unpin" : "work.pin", page.pinned ? "pin.slash" : "pin") {
      ws, _ in ws.togglePin()
    }
    let moves = [(-1, "ctx.before"), (1, "ctx.after")].filter { delta, _ in
      let target = position + delta
      return workPages.indices.contains(target) && workPages[target].pinned == page.pinned
    }
    action("work.detach", "macwindow", canDetach(page)) { ws, _ in ws.detachPage() }
    let move = moves.count > 1 ? menu.group("ctx.move") : menu
    for (delta, key) in moves {
      action(key, delta < 0 ? "arrow.left" : "arrow.right", in: move) { ws, item in
        ws.move(item, to: position + delta)
      }
    }
    menu.divide()
    // 关闭目标页不需要选中它；选中会结束原页的编辑并改变关闭语义。
    menu.entry("ui.close_tab", "xmark", !(page.panel?.submitting ?? page.tab.running)) {
      [weak self, weak page] in
      guard let self, let page else { return }
      self.closePage(page)
    }
    let others = closeCandidates(except: page, toRight: false)
    if !others.isEmpty {
      let right = closeCandidates(except: page, toRight: true)
      let distinct = !right.isEmpty && !right.elementsEqual(others, by: { $0 === $1 })
      let close = distinct ? menu.group("ctx.closeGroup") : menu
      for (key, toRight) in [("ctx.other", false), ("ctx.closeRight", true)] where !toRight || distinct {
        let closing = toRight ? right : others
        action(key, "", !closing.contains { $0.panel?.submitting ?? $0.tab.running }, in: close) {
          ws, item in ws.closePages(except: item, toRight: toRight)
        }
      }
    }
    if canReopenPage {
      action("work.reopen", "arrow.uturn.backward") { ws, _ in ws.reopenLastPage() }
    }
    menu.requireTarget { [weak self, weak page] in
      guard let self, let page else { return false }
      return self.workPages.indices.contains(position) && self.workPages[position] === page
        && self.window?.attachedSheet == nil
    }
    return menu
  }

  func closeCandidates(except page: WorkPage, toRight: Bool) -> [WorkPage] {
    guard let first = workPages.firstIndex(where: { $0 === page }) else { return [] }
    let remaining = workPages.enumerated().filter {
      $0.element === page || $0.element.pinned || (toRight && $0.offset < first)
    }.map(\.element)
    let retained = Set(remaining.map { ObjectIdentifier($0.tab) })
    return workPages.filter { item in
      !remaining.contains(where: { $0 === item })
        && (item.panel != nil || !retained.contains(ObjectIdentifier(item.tab)))
    }
  }

  func closePages(except page: WorkPage, toRight: Bool) {
    let closing = closeCandidates(except: page, toRight: toRight)
    guard !closing.isEmpty, let owner else { return }
    let sessions = closing.filter { $0.panel == nil }
    let request = CloseRequest(owner, [self], only: sessions.map(\.tab), tools: closing.compactMap(\.panel))
    guard request.confirm() else { return }
    for item in closing where item.panel?.showingReceipt == false && item.panel?.needsDraftReview == false {
      remember(item)
    }
    request.releaseTools()
    for item in sessions {
      remember(item)
      item.tab.close()
      item.tab.removeFromSuperview()
    }
    workPages.removeAll { item in sessions.contains(where: { $0 === item }) }
    display(page)
  }
}
