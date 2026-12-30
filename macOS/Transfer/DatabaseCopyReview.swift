import AppKit

extension DatabaseCopy {
  func configureReview() {
    direction.image = NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil)
    direction.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
    direction.contentTintColor = Design.accent
    direction.setAccessibilityElement(false)
    sharedLabel.textColor = Design.muted
    for label in [originLabel, targetLabel, sharedName] { label.lineBreakMode = .byTruncatingMiddle }
    for name in [origin, destinationName, sharedName, detailPath] { name.isSelectable = true }
    planActions.alignment = .right
    reviewLabel.textColor = Design.text
    results.backgroundColor = Design.canvas
    resultBox.backgroundColor = Design.canvas
    detailPath.textColor = Design.muted
    detailPath.lineBreakMode = .byTruncatingMiddle
    detailTitle.textColor = Design.text
    for text in [reportText, emptyMessage] {
      text.font = InterfaceType.actionFont
      text.isSelectable = true
      text.textColor = Design.text
    }
    emptyIcon.symbolConfiguration = .init(pointSize: 24, weight: .regular)
    emptyIcon.setAccessibilityElement(false)
    emptyMessage.alignment = .center
    sql.isRichText = false
    sql.font = TextRole.sql.font
    sql.backgroundColor = Design.chrome
    sql.textContainerInset = .init(width: 8, height: 8)
    sql.isVerticallyResizable = true
    sql.autoresizingMask = [.width]
    sql.textContainer?.widthTracksTextView = true
    sql.usesFindBar = true
    sql.setAccessibilityLabel(L("index.preview"))
    previewGrip.setAccessibilityLabel(L("design.previewResize"))
    previewGrip.resize = { [weak self] delta in
      guard let self else { return }
      previewHeight = sqlBox.frame.height + delta
      layout()
    }
    review.add(reviewLabel, planActions, resultBox, previewGrip, detailTitle, detailPath,
      reportText, sqlBox, emptyIcon, emptyMessage)
  }

  /// Only collapse a reviewed pair when every server entry belongs to that exact mapping.
  /// The two connections can have identical captions and still be distinct workspaces.
  func updatePlan(_ job: DatabaseCopyJob) {
    guard let reviewedTarget else { return }
    let selected = mappings.filter(\.included)
    let single = selected.count == 1 && job.items.allSatisfy {
      SQL.sameName($0.str("from"), selected[0].source) && SQL.sameName($0.str("to"), selected[0].target)
    }
    let shared = profile.executionID == reviewedTarget.executionID
    let source = caption(profile), target = caption(reviewedTarget)
    sharedLabel.isHidden = !shared
    sharedName.isHidden = !shared
    sharedName.stringValue = source
    originLabel.stringValue = L("copy.database") + (shared ? "" : "   ·   " + source)
    targetLabel.stringValue = L("copy.destination") + (shared ? "" : "   ·   " + target)
    origin.stringValue = selected.map(\.source).joined(separator: ", ")
    destinationName.stringValue = selected.map(\.target).joined(separator: ", ")
    for label in [originLabel, targetLabel, origin, destinationName, sharedName] { label.toolTip = label.stringValue }

    var actions = [String: Int]()
    for item in job.items { actions[item.str("action"), default: 0] += 1 }
    planActions.stringValue = ["create", "merge", "skip", "rebuild"].compactMap { kind in
      actions[kind].map { copyText("action." + kind) + " × " + String($0) }
    }.joined(separator: "     ")
    planActions.textColor = job.status.flag("destructive") ? .systemRed : Design.muted
    planActions.toolTip = planActions.stringValue
    let columns = results.tableColumns
    columns[0].title = L(single ? "ui.table" : "copy.table")
    columns[1].isHidden = single
    columns[3].isHidden = actions["merge"] == nil
    previousResultWidth = 0
    let failed = !job.error.isEmpty
    emptyIcon.image = NSImage(systemSymbolName: failed ? "exclamationmark.triangle" : "tablecells",
      accessibilityDescription: nil)
    emptyIcon.contentTintColor = failed ? .systemRed : Design.muted
    emptyMessage.stringValue = failed ? job.error : copyText("phase." + job.phase.rawValue)
    emptyMessage.toolTip = emptyMessage.stringValue
  }

  func layoutReview(_ job: DatabaseCopyJob) {
    let edge = DialogActions.inset, gap = DialogActions.gap
    let w = review.bounds.width, h = review.bounds.height, width = w - 2 * edge
    let shared = !sharedName.isHidden
    let sharedWidth = shared ? min(width * 0.42, max(width * 0.3, ceil(sharedName.intrinsicContentSize.width) + gap)) : 0
    let half = floor((width - sharedWidth - (shared ? 24 : 0) - 48) / 2)
    let right = edge + half + 48
    originLabel.box(edge, 35, half, 17)
    origin.box(edge, 9, half, 22)
    direction.box(edge + half + 12, 19, 24, 24)
    targetLabel.box(right, 35, half, 17)
    destinationName.box(right, 9, half, 22)
    sharedLabel.box(w - edge - sharedWidth, 35, sharedWidth, 17)
    sharedName.box(w - edge - sharedWidth, 9, sharedWidth, 22)

    let empty = job.items.isEmpty
    for view in [reviewLabel, planActions, resultBox] { view.isHidden = empty }
    emptyIcon.isHidden = !empty
    emptyMessage.isHidden = !empty
    let details = detailRow != nil
    detailTitle.isHidden = !details
    detailPath.isHidden = !details
    reportText.isHidden = !details || reportText.stringValue.isEmpty
    previewGrip.isHidden = sqlBox.isHidden
    if empty {
      emptyIcon.box(floor(w / 2) - 16, floor(h / 2) + gap, 32, 32)
      emptyMessage.box(edge, gap, width, floor(h / 2) - gap)
      return
    }

    let heading = min(ceil(reviewLabel.intrinsicContentSize.width) + gap, width / 2)
    reviewLabel.box(edge, h - 30, heading, 22)
    planActions.box(edge + heading + gap, h - 30, width - heading - gap, 22)
    let top = h - 38
    let rows = CGFloat(job.items.count) * (results.rowHeight + results.intercellSpacing.height)
    let tableHeight = rows + (results.headerView?.frame.height ?? 24)
    var bottom = max(gap, top - tableHeight)
    if details {
      let reportHeight = reportText.isHidden ? 0 : ceil(reportText.sizeThatFits(
        NSSize(width: width, height: .greatestFiniteMagnitude)).height) + gap
      if !sqlBox.isHidden {
        let available = top - reportHeight - 48
        let suggested = max(available - tableHeight, floor(available * 0.35))
        let height = min(max(78, previewHeight ?? suggested), max(78, available - min(102, tableHeight)))
        bottom = gap
        sqlBox.box(edge, bottom, width, height)
        bottom += height + 4
      } else {
        bottom = max(gap, top - tableHeight - reportHeight - 36)
      }
      reportText.box(edge, bottom, width, reportHeight)
      bottom += reportHeight
      let labelWidth = ceil(detailTitle.intrinsicContentSize.width) + gap
      detailTitle.box(edge, bottom + 3, labelWidth, 20)
      detailPath.box(edge + labelWidth + gap, bottom + 3, width - labelWidth - gap, 20)
      previewGrip.box(edge, bottom + 26, width, 8)
      bottom += 36
    }
    resultBox.box(edge, bottom, width, top - bottom)
    resizeResults(width: width, counts: !job.requestID.isEmpty && options.mode != .schema)
  }

  private func resizeResults(width: CGFloat, counts: Bool) {
    guard width != previousResultWidth || counts != showingCounts else { return }
    previousResultWidth = width
    showingCounts = counts
    let columns = results.tableColumns
    for col in columns.dropFirst(5) { col.isHidden = !counts }
    if columns[1].isHidden {
      columns[2].width = counts ? 154 : 204
      columns[3].width = counts ? 110 : 144
      columns[4].width = counts ? 108 : 148
    } else {
      columns[2].width = counts ? 100 : 132
      columns[3].width = counts ? 96 : 112
      columns[4].width = counts ? 84 : 92
    }
    let other = columns.dropFirst(2).filter { !$0.isHidden }.reduce(CGFloat(0)) { $0 + $1.width }
    let names = width - 16 - other
    columns[0].width = max(106, columns[1].isHidden ? names : floor(names / 2))
    columns[1].width = columns[0].width
  }
}
