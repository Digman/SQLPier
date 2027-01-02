import AppKit

extension NSTextField {
  func centerPageNumber(x: CGFloat, width: CGFloat, middle: CGFloat) {
    let height = ceil(intrinsicContentSize.height)
    box(x, (middle - height / 2).rounded(.down), width, height)
  }
}

extension QueryPane {
  var hasActiveRule: Bool { columnFilter != nil || cacheOrder != nil }
  var hasGridFilter: Bool { !filter.stringValue.isEmpty || hasActiveRule }
  var displayedOrder: CacheOrder? {
    sortIndex.map { CacheOrder(column: $0, ascending: ascending) } ?? cacheOrder
  }

  private var orderLabel: String? {
    guard let order = cacheOrder, cols.indices.contains(order.column) else { return nil }
    return L("cache.sortLabel", [
      "column": cols[order.column], "direction": order.ascending ? "↑" : "↓",
    ])
  }

  func sortDirection(for column: Int) -> Bool? {
    if let sortIndex { return sortIndex == column ? ascending : nil }
    return cacheOrder?.column == column ? cacheOrder?.ascending : nil
  }

  func sortPage(column: Int?, ascending: Bool) {
    guard canUseGrid, gridEditing.canLeave() else { return }
    sortIndex = column
    self.ascending = ascending
    if column == nil && cacheOrder != nil {
      cacheOrder = nil
      applyFilter()
    } else {
      renderGrid()
    }
  }

  /// Only stop local reads. Keep the last published page during navigation
  /// or return to the unfiltered result when a new scan was cancelled.
  func cancelFilterRead() {
    guard let token = filterRead else { return }
    generation += 1
    token.cancel()
    filterRead = nil
    pageLoading = false
    gridEditing.returnTo = nil
    if requestedPage != nil {
      requestedPage = nil
      if grid.waitingRows != nil { renderGrid(refreshFilter: true) }
    } else {
      invalidateFilter()
      columnFilter = nil
      if cacheOrder != nil { sortIndex = nil }
      cacheOrder = nil
      filter.stringValue = ""
      page = 0
      // During update readback, rows already holds the new, unfiltered first page.
      guard grid.waitingRows != nil else { reloadPage(); return }
      renderGrid(refreshFilter: true)
    }
    workspace?.updateRun()
  }

  /// 'pages' and 'resultRows' describe the immutable original. Copy All,
  /// export and the profiler must never mistake a filtered page for the source.
  var effectiveSize: Int { min(pageSize, pageLimit) }
  var sourcePages: Int {
    guard logicalPages, pages > 0 else { return pages }
    return (resultRows + effectiveSize - 1) / effectiveSize
  }

  // 即使当前只显示一页，切换到更小的页容量时也需要保留完整的命中顺序。
  var needsProjection: Bool { sourcePages > 1 || (logicalPages && resultRows > 100) }

  var visiblePages: Int {
    if (filterRead != nil && requestedPage == nil) || filterIssue != nil { return 0 }
    if let filteredResult {
      return filteredResult.canResize ? (filteredResult.count + effectiveSize - 1) / effectiveSize : filteredResult.pages
    }
    if hasGridFilter && display.isEmpty { return 0 }
    return sourcePages
  }

  var filteredCount: Int { filteredResult?.count ?? display.count }

  func refreshResultCount() {
    if sessionLost {
      scope.stringValue = L("perf.lost")
      return
    }
    let count = hasGridFilter ? filteredCount : resultRows
    scope.stringValue =
      filterRead != nil && requestedPage == nil
      ? L("layout.scanning")
      : filterIssue == nil && !cols.isEmpty
        ? L(running ? "query.received" : "layout.resultCount", ["n": count.formatted()]) : ""
  }

  func invalidateFilter() {
    if let token = filterRead {
      token.cancel()
      filterRead = nil
      pageLoading = false
    }
    requestedPage = nil
    filteredResult = nil
    filterIssue = nil
  }

  /// Only a changed filter or explicit whole-cache order rebuilds the index.
  /// Header sorting is local to the displayed page.
  func applyFilter(debounce: Bool = false) {
    guard gridEditing.canLeave() else { return }
    guard !running, !pendingStart, !closedSession, !failed, !job.isEmpty else { return }
    let previousPage = page
    let wasFiltered = filteredResult != nil || filterRead != nil || filterIssue != nil
    invalidateFilter()
    page = 0
    if let condition = columnFilter,
      !cols.indices.contains(condition.column)
        || !SQL.sameName(cols[condition.column], condition.name)
    {
      columnFilter = nil
    }
    if let order = cacheOrder {
      sortIndex = nil
      if !(typedPage || logicalPages) || !cols.indices.contains(order.column)
        || (!needsProjection && !ColumnFilter.loaded(order.column, rows: rows)) {
        cacheOrder = nil
      } else if !needsProjection {
        // One page needs no index. Preserve the whole-cache choice for
        // the next insert, which can make the result span pages again.
        sortIndex = order.column
        ascending = order.ascending
      }
    }
    if needsProjection && hasGridFilter {
      let snapshot = ResultFilter.Snapshot(
        source: resultPage, names: cols, pages: pages, count: resultRows, lite: profile.lite,
        typed: typedPage, truncated: resultTruncated, pageSize: logicalPages ? pageSize : nil,
        pageLimit: pageLimit)
      let query = filter.stringValue
      let rule = columnFilter
      let order = cacheOrder
      readFilteredPage(debounce: debounce) { progress in
        try ResultFilter.project(
          snapshot, search: query, condition: rule, order: order, progress: progress)
      }
    } else if needsProjection && (wasFiltered || previousPage != 0 || pageLoading) {
      reloadPage()
    } else {
      if let rule = columnFilter, !ColumnFilter.loaded(rule.column, rows: rows) {
        filterIssue = L("grid.deferredCondition")
      }
      renderGrid(refreshFilter: true)
    }
  }

  var canResizeResult: Bool {
    logicalPages && mode.isEmpty && !pendingStart && !pageLoading && !running && !failed
      && !closedSession && !statusUnknown && !job.isEmpty && !cols.isEmpty && filterIssue == nil
      && !gridEditing.pending && (filteredResult?.canResize ?? true)
  }

  @objc func choosePageSize() {
    let index = sizeChoice.indexOfSelectedItem
    sizeChoice.selectItem(at: LogicalPage.sizes.firstIndex(of: pageSize)!)
    if LogicalPage.sizes.indices.contains(index) { changePageSize(LogicalPage.sizes[index]) }
  }

  func changePageSize(_ size: Int) {
    guard canResizeResult, LogicalPage.sizes.contains(size), size != pageSize, gridEditing.canLeave() else { return }
    let capacity = min(size, pageLimit)
    let selected = grid.selectedRow
    let anchor = sortIndex == nil && !textMode && display.indices.contains(selected) ? selected : 0
    let position = page * effectiveSize + anchor
    let count = filteredResult?.count ?? resultRows
    if effectiveSize == capacity || count <= min(capacity, effectiveSize) {
      pageSize = size
      updateResultNavigation()
      updateFilterSummary()
      layoutRegions()
      return
    }
    readCachedPage(position / capacity, size: size, focus: selected >= 0 && !textMode && sortIndex == nil ? position % capacity : nil)
  }

  /// 只读已完成的缓存，不触发查询终态、历史、事务及整个输出栏重绘。
  func jump(_ by: Int) {
    let target = page + by
    guard mode.isEmpty, !pendingStart, !pageLoading, !running, !failed, !closedSession,
      !statusUnknown, !job.isEmpty, by != 0, (0..<visiblePages).contains(target),
      gridEditing.canLeave() else { return }
    readCachedPage(target, size: pageSize)
  }

  private func readCachedPage(_ target: Int, size: Int, focus: Int? = nil) {
    let source = resultPage
    let index = filteredResult
    let snapshot = ResultFilter.Snapshot(source: source, names: cols, pages: pages, count: resultRows,
      lite: profile.lite, typed: typedPage, truncated: resultTruncated,
      pageSize: logicalPages ? size : nil, pageLimit: pageLimit)
    let progress = Progress(totalUnitCount: 1)
    generation += 1
    let expected = generation
    requestedPage = target
    filterRead = progress
    pageLoading = true
    cancelSelectionRead()
    gridVersion += 1
    workspace?.updateRun()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result {
        if let index {
          return try index.rows(at: target, size: size, progress: progress)
        }
        return try snapshot.pageRows(target, progress: progress)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.filterRead === progress, !progress.isCancelled,
          self.generation == expected, self.requestedPage == target,
          self.resultPage == source, !self.closedSession else { return }
        self.filterRead = nil
        self.requestedPage = nil
        self.pageLoading = false
        switch result {
        case .success(let rows):
          let needsLayout = self.pageSize != size || self.grid.waitingRows != nil
          // 页内重排不改变缓存索引。新页发布后恢复索引的顺序。
          if self.cacheOrder != nil { self.sortIndex = nil }
          self.pageSize = size
          self.page = target
          self.rows = rows
          if self.gridEditing.visible && self.gridEditing.error { self.gridEditing.note() }
          // 同一个视图内翻页不会改变控件几何；保持页码、选择器和工具栏的布局稳定。
          self.reloadGridRows(resetScroll: true, reuseCells: !needsLayout)
          if self.textMode { self.renderText() }
          if needsLayout { self.layoutRegions() }
          if let focus, self.display.indices.contains(focus) {
            self.grid.selectRowIndexes([focus], byExtendingSelection: false)
            self.grid.scrollRowToVisible(focus)
          }
          self.updateFilterSummary()
        case .failure(let error):
          self.gridEditing.returnTo = nil
          if let failure = error as? PierError, failure.expired || failure.serviceOffline {
            self.pageFailure(error)
            return
          }
          if self.grid.waitingRows != nil { self.renderGrid(refreshFilter: true) }
          let text = L("query.pageFailed", ["reason": error.localizedDescription])
          self.summary.stringValue = text
          self.summary.toolTip = text
          self.summary.textColor = .systemRed
          if self.gridEditing.visible { self.gridEditing.note(text, problem: true) }
        }
        self.workspace?.updateRun()
      }
    }
  }

  func reloadFilteredPage() {
    guard let index = filteredResult, (0..<visiblePages).contains(page) else {
      applyFilter()
      return
    }
    let target = page, size = pageSize
    readFilteredPage(debounce: false) { progress in
      (index, try index.rows(at: target, size: size, progress: progress))
    }
  }

  private func readFilteredPage(
    debounce: Bool, work: @escaping (Progress) throws -> (ResultFilter, Cells)
  ) {
    let token = Progress(totalUnitCount: Int64(pages))
    filterRead = token
    pageLoading = true
    generation += 1
    let expected = generation
    let origin = resultPage
    // Keep the previous grid visible while its replacement is being built.
    // pageLoading disables edits, copy and context actions against stale rows.
    cancelSelectionRead()
    gridVersion += 1
    if grid.waitingRows == nil { pager.stringValue = "…" }
    back.isEnabled = false
    next.isEnabled = false
    refreshResultCount()
    updateFilterSummary()
    layoutRegions()
    workspace?.updateRun()
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + (debounce ? 0.18 : 0)) {
      [weak self] in
      guard !token.isCancelled else { return }
      let result = Result { try work(token) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.filterRead === token, !token.isCancelled, self.generation == expected,
          self.resultPage == origin, !self.closedSession
        else { return }
        self.filterRead = nil
        self.pageLoading = false
        switch result {
        case .success(let (index, matches)):
          self.filteredResult = index
          self.rows = matches
        case .failure(let error):
          self.filteredResult = nil
          self.rows = []
          self.filterIssue = error.localizedDescription
          self.page = 0
        }
        self.renderGrid(refreshFilter: true)
        self.workspace?.updateRun()
      }
    }
  }

  func updateFilterSummary() {
    guard mode.isEmpty, !running, !failed, !statusUnknown else { return }
    let deferred = filteredResult?.deferred ?? rows.contains { $0.contains { $0 is DeferredCell } }
    filter.placeholderString = L(deferred ? "large.filter" : "ui.filter_page")
    filter.setAccessibilityLabel(filter.placeholderString)
    filter.toolTip = L("grid.searchHelp") + (deferred ? "\n" + L("grid.searchDeferred") : "")
    var text = [String]()
    if logicalPages && pageLimit < pageSize { text.append(sizeHint) }
    if let issue = filterIssue {
      text.append(L("grid.searchFailed", ["reason": issue]))
    } else if filterRead != nil && requestedPage == nil {
      text.append(L("grid.scanning"))
    } else if hasGridFilter {
      if columnFilter != nil || !filter.stringValue.isEmpty { text.append(matchSummary) }
      if let orderLabel { text.append(orderLabel) }
      if deferred && !filter.stringValue.isEmpty { text.append(L("grid.searchDeferred")) }
    }
    if refreshedRows != nil || resultTruncated || sessionLost || cols.isEmpty {
      text.insert(message, at: 0)
    }
    summary.stringValue = text.filter { !$0.isEmpty }.joined(separator: " · ")
    summary.textColor =
      filterIssue != nil
      ? .systemRed
      : (sessionLost || refreshedRows?.partial == true) ? .systemOrange : Design.accent
    summary.toolTip = hasGridFilter || filterIssue != nil ? summary.stringValue : message
  }

  private var matchSummary: String {
    L("grid.filtered", ["shown": filteredCount.formatted(), "total": resultRows.formatted()])
  }

  var sizeHint: String {
    pageLimit < pageSize ? L("query.widePage", ["n": String(pageLimit)]) : L("browse.size")
  }

  func updateResultNavigation() {
    refreshResultCount()
    guard requestedPage == nil else { return }
    if let index = LogicalPage.sizes.firstIndex(of: pageSize), sizeChoice.indexOfSelectedItem != index {
      sizeChoice.selectItem(at: index)
    }
    if sizeChoice.toolTip != sizeHint { sizeChoice.toolTip = sizeHint }
    let total = visiblePages
    pager.stringValue = pageLoading ? "…" : "\(total > 0 ? page + 1 : 0) / \(total)"
    pager.toolTip = pageLoading || filterIssue != nil ? nil : hasGridFilter ? matchSummary : nil
    let available = !pageLoading && !running && !failed && !gridEditing.pending
    back.isEnabled = available && page > 0 && total > 0
    next.isEnabled = available && page + 1 < total
  }

  func renderGrid(refreshFilter: Bool = false) {
    reloadGridRows(resetScroll: refreshFilter)
    if refreshFilter { updateFilterSummary() }
    if textMode && mode.isEmpty { renderText() }
    layoutRegions()
  }

  /// 刷新整个输出区时，由 refreshOutput 统一更新文本和布局。
  func reloadGridRows(resetScroll: Bool = false, reuseCells: Bool = false) {
    cancelSelectionRead()
    gridVersion += 1
    // A readback starts at page zero. Restore the user's page from the
    // new cache before painting, keeping page zero for failure or cancel.
    if grid.waitingRows != nil && gridEditing.destinationPage != page {
      gridEditing.resultLoaded()
      if pageLoading { return }
    }
    if let i = sortIndex, !cols.indices.contains(i) || !ColumnFilter.loaded(i, rows: rows) {
      sortIndex = nil
    }
    let oldCount = display.count
    let indexed = filteredResult != nil
    display =
      filterIssue == nil && (!hasGridFilter || !needsProjection || indexed)
      ? ColumnFilter.page(
        rows, search: indexed ? "" : filter.stringValue, condition: indexed ? nil : columnFilter,
        order: sortIndex, ascending: ascending) : []
    clearCondition.title = columnFilter?.label ?? orderLabel ?? ""
    updateResultNavigation()
    let clear = L(columnFilter != nil ? "grid.clearColumn" : "grid.resetSort")
    clearCondition.toolTip = [clearCondition.title, clear].joined(separator: "\n")
    clearCondition.setAccessibilityLabel(clearCondition.toolTip)
    let mounted = grid.waitingRows
    let refresh = mounted != nil && tableResult && gridEditing.returnTo != nil
    if !refresh || waitingNavigation?.order != displayedOrder { grid.headerView?.needsDisplay = true }
    grid.endRowWait()
    waitingNavigation = nil
    if refresh && mounted == display.count {
      grid.anchor = nil
    } else {
      grid.deselectAll(nil)
      grid.clearBlock()
    }
    // Only a validated page of the same result can reuse the mounted rows.
    // Unlike write readback, paging still clears selection and scrolls up.
    let paging = reuseCells && oldCount == display.count && !textMode && !gridEditing.pending
    if refresh || paging {
      if let mounted { grid.resizeRows(from: mounted, to: display.count) }
      grid.refreshCells(display)
    } else {
      grid.reloadData()
    }
    if !refresh && resetScroll && !display.isEmpty { grid.scrollRowToVisible(0) }
    gridEditing.resultLoaded()
    if !refresh || mounted != display.count { marks.needsDisplay = true }
  }
}
