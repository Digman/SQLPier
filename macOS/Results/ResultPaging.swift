import AppKit

extension QueryPane {
  var hasGridFilter: Bool { !filter.stringValue.isEmpty || columnFilter != nil }

  /// 'pages' and 'resultRows' describe the immutable original. Copy All,
  /// export and the profiler must never mistake a filtered page for the source.
  var visiblePages: Int {
    if filterRead != nil || filterIssue != nil { return 0 }
    if let filteredResult { return filteredResult.pages }
    if hasGridFilter && display.isEmpty { return 0 }
    return pages
  }

  var filteredCount: Int { filteredResult?.count ?? display.count }

  func refreshResultCount() {
    if sessionLost {
      scope.stringValue = L("perf.lost")
      return
    }
    let count = hasGridFilter ? filteredCount : resultRows
    scope.stringValue =
      filterRead != nil
      ? L("layout.scanning")
      : filterIssue == nil && !cols.isEmpty ? L("layout.resultCount", ["n": count.formatted()]) : ""
  }

  func invalidateFilter() {
    if let token = filterRead {
      token.cancel()
      filterRead = nil
      pageLoading = false
    }
    filteredResult = nil
    filterIssue = nil
  }

  /// Called on search/column changes only. Sorting is local to a displayed
  /// page and never triggers a scan. A new query has its own polling generation.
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
    if pages > 1 && hasGridFilter {
      let snapshot = ResultFilter.Snapshot(
        source: resultPage, names: cols, pages: pages, count: resultRows, lite: profile.lite,
        typed: typedPage, truncated: resultTruncated)
      let query = filter.stringValue
      let rule = columnFilter
      readFilteredPage(debounce: debounce) { progress in
        try ResultFilter.scan(snapshot, search: query, condition: rule, progress: progress)
      }
    } else if pages > 1 && (wasFiltered || previousPage != 0 || pageLoading) {
      rows = []
      pageLoading = true
      renderGrid()
      reloadPage()
    } else {
      if let rule = columnFilter, !ColumnFilter.loaded(rule.column, rows: rows) {
        filterIssue = L("grid.deferredCondition")
      }
      renderGrid(resetScroll: true)
      updateFilterSummary()
    }
  }

  func jump(_ by: Int) {
    guard gridEditing.canLeave() else { return }
    let target = page + by
    guard !pendingStart, !pageLoading, !running, !failed, (0..<visiblePages).contains(target) else {
      return
    }
    page = target
    reloadPage()
  }

  func reloadFilteredPage() {
    guard let index = filteredResult, (0..<index.pages).contains(page) else {
      applyFilter()
      return
    }
    let target = page
    readFilteredPage(debounce: false) { progress in
      (index, try index.rows(at: target, progress: progress))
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
    rows = []
    renderGrid()
    updateFilterSummary()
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
          self.filterIssue = error.localizedDescription
          self.page = 0
        }
        self.renderGrid(resetScroll: true)
        self.updateFilterSummary()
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
    if let issue = filterIssue {
      text.append(L("grid.searchFailed", ["reason": issue]))
    } else if filterRead != nil {
      text.append(L("grid.scanning"))
    } else if hasGridFilter {
      text.append(matchSummary)
      if deferred && !filter.stringValue.isEmpty { text.append(L("grid.searchDeferred")) }
    }
    if refreshedRows != nil || resultTruncated || sessionLost || cols.isEmpty {
      text.insert(message, at: 0)
    }
    summary.stringValue = text.filter { !$0.isEmpty }.joined(separator: "   ·   ")
    summary.textColor =
      filterIssue != nil
      ? .systemRed
      : (sessionLost || refreshedRows?.partial == true) ? .systemOrange : Design.accent
    summary.toolTip = hasGridFilter || filterIssue != nil ? summary.stringValue : message
  }

  private var matchSummary: String {
    L("grid.filtered", ["shown": filteredCount.formatted(), "total": resultRows.formatted()])
  }

  func renderGrid(resetScroll: Bool = false) {
    cancelSelectionRead()
    gridVersion += 1
    if let i = sortIndex, !cols.indices.contains(i) || !ColumnFilter.loaded(i, rows: rows) {
      sortIndex = nil
    }
    let indexed = filteredResult != nil
    display =
      filterIssue == nil && (!hasGridFilter || pages <= 1 || indexed)
      ? ColumnFilter.page(
        rows, search: indexed ? "" : filter.stringValue, condition: indexed ? nil : columnFilter,
        order: sortIndex, ascending: ascending) : []
    clearCondition.title = columnFilter?.label ?? ""
    refreshResultCount()
    clearCondition.toolTip = [clearCondition.title, L("grid.clearColumn")].joined(separator: "\n")
    clearCondition.setAccessibilityLabel(clearCondition.toolTip)
    pager.stringValue = pageLoading ? "…" : "\(visiblePages > 0 ? page+1 : 0) / \(visiblePages)"
    pager.toolTip = pageLoading || filterIssue != nil ? nil : hasGridFilter ? matchSummary : nil
    back.isEnabled = !pageLoading && page > 0 && visiblePages > 0
    next.isEnabled = !pageLoading && page + 1 < visiblePages
    layoutRegions()
    grid.headerView?.needsDisplay = true
    grid.deselectAll(nil)
    grid.clearBlock()
    grid.reloadData()
    if resetScroll && !display.isEmpty { grid.scrollRowToVisible(0) }
    gridEditing.resultLoaded()
    marks.needsDisplay = true
    if textMode && mode.isEmpty { renderText() }
  }
}
