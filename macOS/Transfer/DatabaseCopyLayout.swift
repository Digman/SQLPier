import AppKit

extension DatabaseCopy {
  func configure() {
    panel.contentView = root
    panel.contentMinSize = .init(width: 840, height: 508)
    panel.title = L("menu.databaseCopy")
    panel.initialFirstResponder = dbSearch
    panel.closeForm = { [weak self] in
      guard let job = self?.job else { return .clean }
      if job.busy { return .busy }
      return job.needsReview ? .review : .clean
    }
    header.edges = .minYEdge
    footer.edges = .maxYEdge
    origin.lineBreakMode = .byTruncatingMiddle
    destination.target = self
    destination.action = #selector(selectTarget)
    destination.setAccessibilityLabel(L("copy.target"))
    destinationName.lineBreakMode = .byTruncatingMiddle
    header.add(originLabel, targetLabel, origin, destination, destinationName, reload,
      direction, sharedLabel, sharedName)
    for (search, key) in [(dbSearch, "copy.searchDB"), (tableSearch, "copy.searchTable")] {
      search.delegate = self
      search.placeholderString = L(key)
      search.setAccessibilityLabel(L(key))
    }
    database.delegate = self
    database.setAccessibilityLabel(L("copy.destination"))
    database.completes = false
    setup(dbTable, title: L("copy.searchDB"), columns: [
      ("check", "", 30), ("source", L("copy.database"), 127), ("to", L("copy.destination"), 132),
    ])
    setup(tables, title: L("copy.searchTable"), columns: [
      ("check", "", 30), ("name", L("copy.table"), 200), ("policy", L("copy.conflict"), 156),
    ])
    setup(results, title: L("copy.preview"), columns: [
      ("from", L("copy.table"), 175), ("to", L("copy.toTable"), 175), ("action", L("copy.action"), 120),
      ("conflict", L("copy.keyPolicy"), 106), ("state", L("copy.state"), 90),
      ("inserted", L("copy.inserted"), 68), ("updated", L("copy.updated"), 68),
      ("skipped", L("copy.skipped"), 68), ("unchanged", L("copy.unchanged"), 60),
    ])
    for column in results.tableColumns.dropFirst(5) { column.headerCell.alignment = .center }
    results.rowHeight = 24
    dbTable.toggle = { [weak self] in
      guard let self else { return }
      toggleDatabase(dbTable.selectedRow)
    }
    tables.toggle = { [weak self] in
      guard let self else { return }
      toggleTables(tables.selectedRow)
    }
    for (button, name) in [(mode, modeLabel), (existing, existingLabel), (conflict, conflictLabel)] {
      button.autoenablesItems = false
      button.setAccessibilityLabel(name.stringValue)
      button.target = self
      button.action = #selector(changed)
    }
    create.target = self
    create.action = #selector(changed)
    create.font = InterfaceType.actionFont
    for view in [originLabel, targetLabel, modeLabel, existingLabel, conflictLabel, note, dbHint, tableHint, detail] {
      view.textColor = Design.muted
    }
    selection.add(dbSearch, tableSearch, dbBox, tableBox, dbHint, tableHint, allDatabases, noDatabases,
      retry, mappingLabel, database, modeLabel, existingLabel, conflictLabel, mode, existing, conflict, create, note)
    for button in actions { selection.addSubview(button) }
    configureReview()
    for button in [back, cancel] { button.bezelStyle = .rounded }
    cancel.useLocalKey("\u{1b}")
    progress.style = .bar
    progress.controlSize = .small
    detail.isSelectable = true
    summary.isSelectable = true
    footer.add(summary, detail, progress, back, cancel, primary)
    root.add(header, selection, review, footer)
    root.onResize = { [weak self] in self?.layout() }
    changed()
  }

  func layout() {
    let w = root.bounds.width, h = root.bounds.height
    let edge: CGFloat = 16, gap: CGFloat = 14
    let left = (w * 0.39).rounded(), split = left + edge + gap
    let right = w - split - edge
    header.box(0, h - 62, w, 62)
    originLabel.box(edge, 35, left, 17)
    origin.box(edge, 9, left, 22)
    targetLabel.box(split, 35, right, 17)
    destination.box(split - 2, 5, right - 30, 28)
    destinationName.box(split, 9, right, 22)
    reload.box(w - edge - 27, 6, 28, 28)
    let area = h - 145
    selection.box(0, 83, w, area)
    let top = area - 37
    dbSearch.box(edge, top, left - 113, 25)
    allDatabases.box(edge + left - 109, top - 1, 50, 27)
    noDatabases.box(edge + left - 56, top - 1, 56, 27)
    tableSearch.box(split, top, right - 213, 25)
    let widths: [CGFloat] = [48, 56, 64]
    var x = split + right - 209
    for (i, action) in actions.enumerated() {
      action.box(x, top - 1, widths[i], 27)
      x += widths[i] + 4
    }
    retry.box(w - edge - 28, top - 1, 28, 27)
    dbBox.box(edge, 128, left, top - 137)
    tableBox.box(split, 128, right, top - 137)
    let dbWidth = ((left - 30 - 16) / 2).rounded(.down)
    dbTable.tableColumns[1].width = dbWidth
    dbTable.tableColumns[2].width = dbWidth
    tables.tableColumns[1].width = right - 46 - (options.merging ? 156 : 0)
    dbHint.box(edge, 99, left, 23)
    mappingLabel.box(split, 98, 108, 23)
    database.box(split + 110, 95, right - 110, 27)
    tableHint.box(split, 74, right, 19)
    create.box(edge, 73, left, 22)
    let third = ((w - 2 * edge - 2 * gap) / 3).rounded(.down)
    for (i, pair) in [(modeLabel, mode), (existingLabel, existing), (conflictLabel, conflict)].enumerated() {
      let px = edge + CGFloat(i) * (third + gap)
      pair.0.box(px, 53, third, 18)
      pair.1.box(px - 2, 23, third + 4, 28)
    }
    note.box(edge, 2, w - 2 * edge, 19)
    let compact = job?.busy == false && (job?.requestID.isEmpty == true || job?.phase == .finished)
    let foot: CGFloat = compact ? 60 : 83
    if let job {
      review.box(0, foot, w, h - header.frame.height - foot)
      layoutReview(job)
    }
    footer.box(0, 0, w, foot)
    progress.box(edge, foot - 15, w - 2 * edge, 10)
    let controls: [NSButton] = [back, cancel, primary]
    let buttons = controls.filter { !$0.isHidden }.map {
      ($0, max(90, $0.intrinsicContentSize.width + ($0 === primary ? 28 : 12)))
    }
    let limit = DialogActions(width: w, centerY: compact ? 30 : 23).trailing(buttons)
    let available = limit - edge - DialogActions.gap
    summary.box(edge, compact ? 30 : 43, compact ? available : w - 2 * edge, 21)
    detail.box(edge, compact ? 8 : 11, available, 22)
  }

  @objc func changed() {
    let data = options.mode == .data, schema = options.mode == .schema
    if (data && options.existing == .rebuild) || (schema && options.existing == .keep) {
      existing.selectItem(at: schema ? 1 : 0)
    }
    existing.item(at: 0)?.isEnabled = !schema
    existing.item(at: 2)?.isEnabled = !data
    create.isEnabled = !data
    conflict.isEnabled = options.merging
    tables.tableColumns[2].isHidden = !options.merging
    note.stringValue = options.existing == .rebuild ? L("copy.rebuildWarning")
      : options.merging ? copyText("note." + options.conflict.rawValue) : L("copy.skipNote")
    note.textColor = options.existing == .rebuild ? .systemRed : Design.muted
    note.toolTip = note.stringValue
    problem = ""
    refreshChecks()
  }

  func update() {
    let busy = job?.busy == true
    panel.transferring = busy
    panel.standardWindowButton(.closeButton)?.isEnabled = !busy
    selection.isHidden = job != nil
    review.isHidden = job == nil
    destination.isEnabled = job == nil && !targets.isEmpty
    destination.isHidden = job != nil
    destinationName.isHidden = job == nil
    reload.isHidden = job != nil
    direction.isHidden = job == nil
    if job == nil {
      sharedLabel.isHidden = true
      sharedName.isHidden = true
      originLabel.stringValue = L("copy.source")
      targetLabel.stringValue = L("copy.target")
      originLabel.toolTip = nil
      targetLabel.toolTip = nil
      origin.stringValue = caption(profile)
      origin.toolTip = origin.stringValue
    }
    back.isHidden = job == nil || busy || job?.needsReview == true
    cancel.title = L(busy ? "ui.stop" : "ui.close")
    cancel.isEnabled = !busy || job?.cancelling != true
    let cleanup = job?.phase == .cleanupPending
    primary.isHidden = job != nil && job?.phase != .ready && job?.phase != .missing && !cleanup
    let destructive = job?.phase == .ready && job?.status.flag("destructive") == true
    primary.hasDestructiveAction = destructive
    primary.symbol = destructive ? "exclamationmark.triangle" : ""
    primary.contentTintColor = destructive ? .systemRed : nil
    progress.isHidden = !busy
    var problemText = problem
    if let job {
      primary.title = L(cleanup ? "copy.retryCleanup" : job.phase == .missing ? "copy.checkReceipt" :
        destructive ? "copy.rebuildNow" : "copy.start")
      primary.isEnabled = cleanup || job.phase == .missing || (job.canStart && problem.isEmpty)
      let status = job.status, total = status.num("total"), done = status.num("complete")
      let stage = status.str("stage")
      let phase = job.cancelling && busy ? L("copy.stopping") : copyText("phase." + job.phase.rawValue)
      let count = total == 1 ? L("copy.oneTable") : L("copy.tablesCount", ["n": String(total)])
      reviewLabel.stringValue = mode.title + "   ·   " + count
      progress.isIndeterminate = total == 0 || stage == "inspect"
      progress.maxValue = Double(max(total, 1))
      progress.doubleValue = Double(done)
      if busy && progress.isIndeterminate { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
      summary.stringValue = phase
      if total > 0 && !job.requestID.isEmpty { summary.stringValue += "   ·   \(done) / \(total)" }
      let row = status.num("current")
      if let inspecting = status["inspecting"] as? [String], inspecting.count == 3 {
        let from = inspecting[2].isEmpty ? SQL.ident(inspecting[0]) : SQL.qualified(inspecting[0], inspecting[2])
        summary.stringValue += "   ·   \(from)  →  \(SQL.ident(inspecting[1]))"
      } else if (!busy || stage == "rows") && !job.requestID.isEmpty && options.mode != .schema {
        let rows = busy && job.items.indices.contains(row) ? [job.items[row]] : job.items
        let totals = ["inserted", "updated", "skipped", "unchanged"].map { key in
          let count = rows.reduce(0) { $0 + (($1["report"] as? Object)?.num(key) ?? 0) }
          return "\(copyText(key)) \(count)"
        }
        summary.stringValue += "   ·   " + totals.joined(separator: "   ")
      }
      if job.phase == .missing || job.phase == .unknown {
        problemText = L("copy.checkTarget")
      } else if !job.error.isEmpty && (busy || !job.items.isEmpty) {
        problemText = job.error
      } else if busy {
        let step = stage.isEmpty ? phase : copyText("stage." + stage)
        detail.stringValue = step + (job.items.indices.contains(row)
          ? "   ·   " + SQL.qualified(job.items[row].str("to"), job.items[row].str("table")) : "")
      } else if job.items.isEmpty {
        detail.stringValue = mode.title + "   ·   " + existing.title
      } else if destructive && problemText.isEmpty {
        problemText = L("copy.rebuildWarning")
      } else {
        detail.stringValue = L(status.flag("actionable") ? "copy.selectDetail" : "copy.allSkipped")
      }
    } else {
      let count = mappings.filter(\.included).count
      primary.title = L("copy.preview")
      primary.isEnabled = target != nil && count > 0 && reader == nil
      database.isEnabled = active != nil
      for button in actions { button.isEnabled = !visible.isEmpty }
      for button in [allDatabases, noDatabases] { button.isEnabled = !shown.isEmpty }
      retry.isEnabled = catalog == nil && active != nil
      dbHint.stringValue = reader != nil ? L("copy.loading") :
        L("copy.databasesCount", ["n": String(count), "total": String(mappings.count)])
      if let active { dbHint.stringValue = active.source + "   ·   " + dbHint.stringValue }
      dbHint.toolTip = dbHint.stringValue
      if catalog != nil { tableHint.stringValue = L("copy.loading") }
      else if let active, let names {
        tableHint.stringValue = L("copy.tableCount", ["n": String(active.selectedCount ?? 0),
          "total": String(names.count), "shown": String(visible.count)])
      } else { tableHint.stringValue = L(active == nil ? "copy.noSelection" : "catalog.incomplete") }
      summary.stringValue = target == nil ? L("copy.openTarget") : L("copy.choose")
      detail.stringValue = L("copy.hint")
    }
    if !problemText.isEmpty { detail.stringValue = problemText }
    primary.style = primary.isEnabled && !destructive ? .primary : .action
    primary.setAccessibilityLabel(primary.title)
    primary.useLocalKey(job == nil ? "\r" : "")
    cancel.refreshLocalHint()
    detail.textColor = problemText.isEmpty ? Design.muted : .systemRed
    detail.toolTip = detail.stringValue
    summary.toolTip = summary.stringValue
    layout()
  }
}
