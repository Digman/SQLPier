import AppKit

/// 仅在后台明确报告 auditPage 能力时创建。游标是上一页最后一条记录的 ID，不是行偏移。
final class MCPAudit: NSObject {
  typealias Row = MCPActivityRow
  let period = popup(QueryHistoryFilter.Period.allCases.map(\.title))
  let connection = popup([L("audit.connections")])
  let previous = Button(icon: "chevron.left", tip: L("ui.previous_page")) {}
  let next = Button(icon: "chevron.right", tip: L("ui.next_page")) {}
  let page = label("", InterfaceType.body, .medium)
  let warning = label(L("audit.degraded"), InterfaceType.caption, .medium)
  var requestPage: (() -> Void)?
  private var cursors = [Int]()
  private var nextBefore: Int?
  private var displayedSince: Int?
  private var requestedSince: Int?
  private var busy = false
  var isFirst: Bool { cursors.isEmpty }

  override init() {
    super.init()
    period.setAccessibilityLabel(L("history.allTime"))
    connection.setAccessibilityLabel(L("audit.connections"))
    for control in [period, connection] {
      control.target = self
      control.action = #selector(reset)
    }
    previous.block = { [weak self] in
      guard let self, !busy, !isFirst else { return }
      cursors.removeLast()
      requestPage?()
    }
    next.block = { [weak self] in
      guard let self, !busy, let nextBefore else { return }
      cursors.append(nextBefore)
      requestPage?()
    }
    page.alignment = .center
    page.toolTip = L("audit.help")
    warning.textColor = .systemOrange
    warning.toolTip = L("audit.degradedHelp")
    warning.setAccessibilityHelp(warning.toolTip)
    warning.isHidden = true
    update()
  }

  func attach(to view: NSView) {
    view.add(period, connection, warning, previous, page, next)
  }

  func layout(_ width: CGFloat) {
    period.box(0, 0, 126, 29)
    next.box(width - 28, 1, 28, 28)
    let pageHeight = ceil(page.intrinsicContentSize.height)
    page.box(next.frame.minX - 78, next.frame.midY - pageHeight / 2, 78, pageHeight)
    previous.box(page.frame.minX - 28, 1, 28, 28)
    warning.box(previous.frame.minX - 104, 2, 100, 24)
    connection.box(134, 0, min(310, warning.frame.minX - 144), 29)
  }

  func setNames(_ names: [String: String]) {
    let selected = connection.selectedItem?.representedObject as? String
    connection.removeAllItems()
    connection.addItem(withTitle: L("audit.connections"))
    for (id, name) in names.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
      let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
      item.representedObject = id
      item.toolTip = id
      connection.menu?.addItem(item)
      if id == selected { connection.select(item) }
    }
  }

  @objc func reset() {
    cursors.removeAll()
    nextBefore = nil
    requestPage?()
  }

  func request(search: String, status: Row.Status?, names: [String: String], now: Date = Date()) -> Object {
    busy = true
    update()
    var input: Object = ["op": "auditPage"]
    input["before"] = cursors.last
    input["connection"] = connection.selectedItem?.representedObject as? String
    input["status"] = status?.rawValue
    // 游标沿用已显示首页的起点。自动刷新可能因用户选中行而被丢弃。
    requestedSince = isFirst ? startTime(now) : displayedSince
    input["since"] = requestedSince
    if !search.isEmpty {
      input["search"] = search
      let ids = names.compactMap { $0.value.localizedCaseInsensitiveContains(search) ? $0.key : nil }
      let prefix = "activity.action."
      var actions = Language.current.strings.compactMap { key, value in
        key.hasPrefix(prefix) && value.localizedCaseInsensitiveContains(search) ? String(key.dropFirst(prefix.count)) : nil
      }
      if actions.contains("transaction") {
        actions += ["transaction_committed", "transaction_rejected", "transaction_rolled_back", "transaction_unknown"]
      }
      if L("audit.local").localizedCaseInsensitiveContains(search) { input["matchLocal"] = true }
      input["matchingIds"] = ids
      input["matchingActions"] = actions
    }
    return input
  }

  private func startTime(_ now: Date) -> Int? {
    let range = QueryHistoryFilter.Period(rawValue: period.indexOfSelectedItem) ?? .all
    guard range != .all else { return nil }
    let days = range == .today ? 1 : range == .week ? 7 : 30
    let calendar = Calendar.current
    return calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: now))
      .map { Int($0.timeIntervalSince1970) }
  }

  func finish(_ result: Result<Any, Error>) throws -> [Object]? {
    busy = false
    nextBefore = nil
    defer { update() }
    guard let reply = try? result.get() as? Object, let rows = reply["rows"] as? [Object],
      let degraded = reply.strictFlag("degraded") else { throw PierError(L("audit.invalid")) }
    let wasDegraded = !warning.isHidden
    warning.isHidden = !degraded
    // 切换存储后，旧游标不再有效。只应用新首页，不显示两份历史的混合结果。
    if wasDegraded != degraded && !isFirst {
      reset()
      return nil
    }
    displayedSince = requestedSince
    nextBefore = reply.strictInt("nextBefore")
    return rows
  }

  func discard() {
    busy = false
    update()
  }

  private func update() {
    previous.isEnabled = !busy && !isFirst
    next.isEnabled = !busy && nextBefore != nil
    page.stringValue = L("audit.page", ["n": String(cursors.count + 1)])
  }
}
