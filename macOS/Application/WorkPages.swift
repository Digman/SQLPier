import AppKit

/// A tool keeps its original query session as an anchor. It never acquires a
/// second lease and changing the visible page cannot change its destination.
enum WorkToolKind: String, Codable {
  case design, structure, builder, object, relationships, comparison, transfer, management

  var symbol: String {
    switch self {
    case .design: return "tablecells.badge.ellipsis"
    case .structure: return "list.bullet.rectangle"
    case .builder: return "line.3.horizontal.decrease.circle"
    case .object: return "doc.text"
    case .relationships: return "point.3.connected.trianglepath.dotted"
    case .comparison: return "rectangle.split.2x1"
    case .transfer: return "arrow.left.arrow.right"
    case .management: return "server.rack"
    }
  }
}

final class WorkPage {
  static let recentBytes = 8 << 20
  let tab: QueryPane
  let panel: ToolPanel?
  var pinned = false
  weak var focus: NSView?
  var paused: Panel?
  weak var pausedTitle: NSTextField?
  weak var resume: NSButton?
  init(_ tab: QueryPane, panel: ToolPanel? = nil) {
    self.tab = tab
    self.panel = panel
  }
  var content: NSView {
    if let paused { return paused }
    if let surface = panel?.surface { return surface }
    return tab
  }
  var title: String { panel?.pageTitle ?? tab.caption }
  var displayTitle: String {
    guard panel == nil, !tab.isTablePage, !tab.dbName.isEmpty,
      let workspace = tab.workspace,
      workspace.singleDatabaseName.map({ !SQL.sameName($0, tab.dbName) }) ?? true
    else { return title }
    return L("ui.query_database", ["query": title, "database": tab.dbName])
  }
  var symbol: String {
    if panel == nil && (tab.statusUnknown || tab.missingReceipt) { return "exclamationmark.triangle" }
    if pinned { return "pin.fill" }
    if let panel { return panel.workKind?.symbol ?? "rectangle" }
    if tab.changed || tab.gridEditing.hasEdits { return "circle.fill" }
    if tab.isTablePage && tab.isView { return "eye" }
    return tab.tableName.isEmpty ? "doc.text" : "tablecells"
  }
}

enum PageOrder {
  /// Pinned pages form a contiguous prefix. Dragging never toggles that state.
  static func destination(_ target: Int, pinned: Bool, pinnedCount: Int, count: Int) -> Int? {
    let lower = pinned ? 0 : pinnedCount
    let end = pinned ? pinnedCount : count
    guard count > 0, pinnedCount >= 0, pinnedCount <= count, lower < end else { return nil }
    return min(max(target, lower), end - 1)
  }
}

extension QueryPane {
  var isTablePage: Bool { dedicatedObject != nil }
  var acceptsEditorCommands: Bool {
    !isTablePage && workspace?.activeTool == nil
  }
  var browserShape: TableShape? {
    guard isTablePage else { return workspace?.shape }
    return TableShape(database: dbName, table: tableName, lite: profile.lite, view: isView)
  }
}

extension Workspace {
  var tabs: [QueryPane] { workPages.compactMap { $0.panel == nil ? $0.tab : nil } }
  var singleDatabaseName: String? {
    let scoped = DatabaseScope.names(profile)
    if !scoped.isEmpty { return scoped.count == 1 ? scoped[0] : nil }
    guard databaseNamesComplete, databaseNames.count == 1 else { return nil }
    return databaseNames[0]
  }
  var current: QueryPane? { selectedPage?.tab }
  var activeTool: ToolPanel? { selectedPage?.panel }
  var pageCount: Int { workPages.count }
  var pageIndex: Int { workPages.firstIndex(where: { $0 === selectedPage }) ?? 0 }
  var index: Int { tabs.firstIndex(where: { $0 === current }) ?? 0 }
  var pagePinned: Bool { selectedPage?.pinned == true }
  var canReopenPage: Bool { !recentPages.isEmpty && window?.attachedSheet == nil }
  var browserNode: Node? {
    guard let tab = current, let node = tab.dedicatedObject else { return tableNode }
    if let verified = tab.catalogObject, SQL.sameName(verified.title, node.title) { return verified }
    return node
  }
  var browserShape: TableShape? { current?.browserShape }
  func page(for tab: QueryPane) -> WorkPage? {
    workPages.first { $0.tab === tab && $0.panel == nil }
  }
  func select(_ i: Int) {
    let sessions = tabs
    guard sessions.indices.contains(i), let page = page(for: sessions[i]) else { return }
    display(page)
  }

  func display(_ page: WorkPage) {
    guard workPages.contains(where: { $0 === page }) else { return }
    let tab = page.tab
    let returning = selectedPage !== page
    owner?.selectFocus(self)
    if let previous = selectedPage, previous !== page {
      if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: previous.content),
        (responder as? NSTextView)?.isFieldEditor != true {
        previous.focus = responder
      }
      if previous.panel == nil {
        let old = previous.tab
        old.gridEditing.finishEditor()
        old.cancelSelectionRead()
        // 信息页只保留轻量位置；结构工具短暂借用原标签时不拆掉原控件。
        if old !== tab { old.retireInfo() }
        // 已停止的表页保留请求身份，切回时不能自动重发读取。
        if old.stoppedPreview == nil, old.previewLoading || old.preview.boxView.isHidden,
          old.previewTarget != nil {
          old.requestNumber += 1
          old.infoPane?.hide()
          old.previewTarget = nil
        }
      } else if let inspector = previous.panel?.controller as? Structure {
        inspector.suspendMetadata()
      }
      previous.content.removeFromSuperview()
    }
    selectedPage = page
    counts.cancelIfStale()
    if page.content.superview !== right { right.addSubview(page.content) }
    followDatabase(of: tab)
    if strip.buttons.dropLast().elementsEqual(workPages, by: { button, item in
      (button as? WorkPageButton)?.page === item && SQL.sameName(button.title, item.displayTitle)
        && button.symbol == item.symbol
    }) {
      strip.selectButton(pageIndex)
      layoutPanels()
    } else {
      refreshPageStrip()
    }
    // An imported document must not start a table read until explicitly opened.
    if page.paused == nil && page.panel == nil {
      if tab.isTablePage && tab.mode.isEmpty {
        tab.showSection("classic.table_data")
      } else {
        tab.reconcilePreview(returning: returning)
      }
    } else if let inspector = page.panel?.controller as? Structure {
      self.inspector = inspector
      inspector.resumeMetadata()
      inspector.selectionChanged()
    }
    updateRun()
    focusPage()
  }

  /// 后台标签完成 USE 时只更新自己的标题，保留当前标签和目录。
  func sessionDatabaseChanged(for tab: QueryPane) {
    if current === tab { followDatabase(of: tab) }
    guard let button = tab.tabButton, let page = button.page else { return }
    let title = page.displayTitle
    guard !SQL.sameName(button.title, title) else { return }
    button.title = title
    button.setAccessibilityLabel(title)
    tab.updateTabIcon()
    strip.selectButton(pageIndex, initial: true)
  }

  /// 选择标签和当前标签执行 USE 共用目录切换，避免 changeDB() 新建页签。
  private func followDatabase(of tab: QueryPane) {
    if !SQL.sameName(tab.dbName, database) {
      database = tab.dbName
      selectDatabaseItem(database)
      startBrowser()
    } else if sampleCatalogSession != (tab.sampleChanged ? tab.session : nil) {
      startBrowser(force: true)
    }
    directory?.bindCurrentTab()
  }

  func focusPage() {
    guard let window, let page = selectedPage, page.content.window === window,
      window.attachedSheet == nil else { return }
    let responder = (window.firstResponder as? NSView)
    if responder?.isDescendant(of: page.content) == true { return }
    if let previous = page.focus, previous.isDescendant(of: page.content), !previous.isHiddenOrHasHiddenAncestor,
      window.makeFirstResponder(previous) { return }
    if let resume = page.resume {
      window.makeFirstResponder(resume)
    } else if let panel = page.panel {
      if let view = panel.preferredFocus, view.isDescendant(of: page.content),
        !view.isHiddenOrHasHiddenAncestor, window.makeFirstResponder(view) { return }
      window.makeFirstResponder(page.content)
    } else {
      let tab = page.tab
      window.makeFirstResponder(tab.isTablePage || tab.top.isHidden ? tab.outputResponder : tab.editor)
    }
  }

  func refreshPageStrip() {
    let buttons: [Button] = workPages.map { page in
      let title = page.displayTitle
      let b = WorkPageButton(title, page.symbol) { [weak self, weak page] in
        guard let self, let page else { return }
        self.display(page)
      }
      b.page = page
      b.workspace = self
      b.setAccessibilityLabel(title)
      if let panel = page.panel {
        b.toolTip = title
        b.setAccessibilityHelp(title)
        b.makeContext = { [weak self, weak panel] in
          guard let self, let panel, let page = self.workPages.first(where: { $0.panel === panel })
          else { return nil }
          return self.pageMenu(page)
        }
      } else {
        page.tab.tabButton = b
        page.tab.updateTabIcon()
        b.makeContext = { [weak self, weak page] in
          guard let page else { return nil }
          return self?.tabMenu(page.tab)
        }
      }
      return b
    }
    strip.populate(buttons + [addTab], selected: pageIndex)
    layoutPanels()
  }

  func togglePin() {
    guard let page = selectedPage, let index = workPages.firstIndex(where: { $0 === page }) else {
      return
    }
    workPages.remove(at: index)
    page.pinned.toggle()
    workPages.insert(page, at: workPages.prefix(while: { $0.pinned }).count)
    refreshPageStrip()
  }

  func move(_ page: WorkPage, to destination: Int) {
    guard let start = workPages.firstIndex(where: { $0 === page }),
      let end = PageOrder.destination(destination, pinned: page.pinned,
        pinnedCount: workPages.prefix(while: { $0.pinned }).count, count: pageCount),
      start != end else { return }
    workPages.remove(at: start)
    workPages.insert(page, at: end)
    refreshPageStrip()
  }

  func showTool(_ tool: ToolPanel) {
    guard let page = workPages.first(where: { $0.panel === tool }) else { return }
    if let owner, owner.active !== self && owner.peer !== self { owner.activate(self) }
    display(page)
    window?.makeKeyAndOrderFront(nil)
  }

  func installTool(_ tool: ToolPanel, on source: QueryPane) {
    guard let anchor = page(for: source) else { return }
    let page = WorkPage(anchor.tab, panel: tool)
    workPages.append(page)
    display(page)
  }

  func removeTool(_ panel: ToolPanel, redisplay: Bool = true) {
    guard let i = workPages.firstIndex(where: { $0.panel === panel }) else { return }
    let removed = workPages.remove(at: i)
    removed.content.removeFromSuperview()
    if !redisplay {
      if selectedPage === removed { selectedPage = nil }
      return
    }
    if selectedPage === removed {
      selectedPage = nil
      if let previous = page(for: removed.tab) { display(previous) }
      else if let first = workPages.first { display(first) }
    } else { refreshPageStrip() }
  }

  var canDetachPage: Bool {
    guard let selectedPage else { return false }
    return canDetach(selectedPage)
  }
  func canDetach(_ page: WorkPage) -> Bool {
    guard page.paused == nil, let owner, window?.attachedSheet == nil, tableWrite == nil else { return false }
    if let panel = page.panel { return !panel.submitting && !panel.showingReceipt }
    let tab = page.tab
    return !tab.running && !tab.pendingStart && !tab.pageLoading && !tab.savingOutput
      && !tab.reconnecting && !tab.statusUnknown && !tab.previewLoading
      && !tab.missingReceipt && !tab.closedSession && tab.rowCheck == nil
      && !tab.gridEditing.pending && tab.gridEditing.borrowed == nil
      && tab.sampleReads.isEmpty && !tab.fetchingFields
      && !owner.toolsOpen.contains(where: { $0.source === tab })
  }

  /// Move the same pane and lease. No SQL is resubmitted to a new session.
  func detachPage() {
    guard canDetachPage, let page = selectedPage, let owner else { return }
    if let panel = activeTool { panel.detachFromPage(); return }
    guard let app = NSApp.delegate as? App, let target = app.makeWindow() else { return }
    let tab = page.tab
    let detached = Workspace(profile, owner: target, restore: true)
    detached.connectionOwner = connectionOwner
    detached.database = tab.dbName
    detached.seq = seq
    detached.selectDatabaseItem(tab.dbName)
    let previous = pageIndex
    tab.cancelSelectionRead()
    tab.discardInfo()
    if tab.previewLoading { tab.requestNumber += 1; tab.previewTarget = nil }
    counts.cancel()
    tab.removeFromSuperview()
    workPages.removeAll { $0 === page }
    selectedPage = nil
    if workPages.isEmpty { newTab() }
    else { display(workPages[min(previous, pageCount - 1)]) }
    owner.updateToolbar()
    tab.workspace = detached
    tab.catalogObject = nil
    detached.workPages.append(page)
    detached.selectedPage = page
    detached.right.addSubview(tab)
    target.workspaces.append(detached)
    target.activate(detached)
    detached.startBrowser()
    detached.refreshPageStrip()
    detached.focusPage()
  }

  func remember(_ page: WorkPage) {
    guard page.panel == nil || page.panel?.draftSQL != nil else { return }
    let item = MainWindow.SavedTab(page)
    guard item.sql.utf8.count <= WorkPage.recentBytes, page.panel == nil || !item.sql.isEmpty else { return }
    recentPages.insert(item, at: 0)
    var bytes = 0
    recentPages = Array(recentPages.prefix(12).prefix {
      bytes += $0.sql.utf8.count
      return bytes <= WorkPage.recentBytes
    })
  }

  func reopenLastPage() {
    guard canReopenPage else { return }
    let saved = recentPages.removeFirst()
    guard DatabaseScope.accepts(saved.database, for: profile) else {
      notice(L("catalog.restore"))
      return
    }
    display(restorePage(saved, trusted: true))
  }

  func closeCurrent() {
    if let selectedPage { closePage(selectedPage) }
  }

  func closePage(_ page: WorkPage) {
    guard let owner, let position = workPages.firstIndex(where: { $0 === page }) else { return }
    let selection = selectedPage
    let request: CloseRequest
    if let panel = page.panel {
      // 关闭标签与取消字段、索引或外键子表单不同，不能把关闭当成 Esc。
      let designer = panel.controller as? TableDesigner
      let nested = designer?.editingIndex != nil || designer?.editingRelation != nil
        || (panel.controller as? Structure)?.closeEditor != nil
      if selection === page && !nested { panel.cancelOperation(nil); return }
      request = CloseRequest(owner, [self], only: [], tools: [panel])
    } else {
      if page.tab.running { notice(L("ui.stop_the_query_first")); return }
      request = CloseRequest(owner, [self], only: [page.tab])
    }
    guard request.confirm(focusBlockingTool: selection === page, stillCurrent: {
      self.selectedPage === selection && self.workPages.indices.contains(position)
        && self.workPages[position] === page
    }) else { return }
    if let panel = page.panel {
      if !panel.showingReceipt && !panel.needsDraftReview { remember(page) }
      request.releaseTools()
      if selection === page, let anchor = self.page(for: page.tab) { display(anchor) }
      else { refreshPageStrip() }
      return
    }
    remember(page)
    page.content.removeFromSuperview()
    page.tab.close()
    workPages.remove(at: position)
    if selection !== page { refreshPageStrip(); return }
    selectedPage = nil
    if workPages.isEmpty { newTab() }
    else { display(workPages[min(position, pageCount - 1)]) }
  }
}
extension Workspace {
  /// Only same-process undo can resume a typed table browser immediately.
  /// SQL and tool drafts always open as text, including drafts in recent pages.
  func restorePage(_ saved: MainWindow.SavedTab, trusted: Bool) -> WorkPage {
    seq += 1
    let tab = QueryPane(self, saved.caption, sql: saved.sql)
    tab.dbName = profile.lite ? "main" : saved.database.isEmpty ? profile.str("database") : saved.database
    tab.changed = saved.draft == true
    tab.editor.setSelectedRange(saved.range)
    let page = WorkPage(tab)
    page.pinned = saved.pinned == true
    if let table = saved.table, saved.valid {
      tab.bindTable(TableShape(database: tab.dbName, table: table, lite: profile.lite, view: saved.view == true))
      if !trusted || saved.paused == true { pauseTable(page) }
    }
    if page.pinned { workPages.insert(page, at: workPages.prefix(while: { $0.pinned }).count) }
    else { workPages.append(page) }
    return page
  }

  private func pauseTable(_ page: WorkPage) {
    let area = Panel(Design.canvas)
    let title = label(page.tab.browserShape?.target ?? page.title, InterfaceType.panelTitle, .semibold)
    title.alignment = .center
    title.lineBreakMode = .byTruncatingMiddle
    let button = Button(L("work.openTable"), "tablecells") { [weak self, weak page] in
      guard let self, let page, self.selectedPage === page, page.paused != nil,
        self.owner?.active === self, SQL.sameName(self.database, page.tab.dbName),
        let shape = page.tab.browserShape, SQL.sameName(page.pausedTitle?.stringValue, shape.target),
        DatabaseScope.accepts(page.tab.dbName, for: self.profile) else { return }
      page.paused?.removeFromSuperview()
      page.paused = nil
      page.resume = nil
      self.display(page)
    }
    area.add(title, button)
    area.onResize = { [weak area] in
      guard let size = area?.bounds.size else { return }
      title.box(20, size.height / 2 + 5, size.width - 40, 24)
      button.box((size.width - 220) / 2, size.height / 2 - 42, 220, 30)
    }
    page.paused = area
    page.pausedTitle = title
    page.resume = button
  }
}

extension QueryPane {
  func bindTable(_ shape: TableShape) {
    tableName = shape.table
    dbName = shape.database
    isView = shape.view
    dedicatedObject = Node(shape.table, shape.view ? "view" : "table")
    top.isHidden = true
    divider.adjustSubviews()
  }
}
