import AppKit

/// Keep the same filter row when changing sections. Query text is always
/// searched in conjunction with the active metadata filters.
final class QueryLibraryFilters: NSView {
  var changed: (() -> Void)?
  var moveTo: ((String) -> Void)?
  var canMove = false { didSet { move.isEnabled = canMove } }
  private let group = popup([])
  private let scope = popup([L("history.thisTab"), L("history.thisConnection")])
  private let database = popup([])
  private let when = popup(QueryHistoryFilter.Period.allCases.map(\.title))
  private let outcome = popup([L("history.allStates")] + QueryRecord.State.allCases.map(\.title))
  private let duration = popup(QueryHistoryFilter.durations.map { $0 == 0 ? L("history.anyDuration") : "≥ \($0) ms" })
  private lazy var move = Button(L("library.moveGroup"), "folder", tip: L("library.moveGroup")) {
    [weak self] in self?.pickGroup()
  }
  private var groups = [String]()
  private var databases = [String]()
  private var history = false
  private var currentGroup: String?
  private var filters = QueryHistoryFilter()
  private var canIncludeArchive = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    let controls = [group, scope, database, when, outcome, duration]
    let labels = [
      "library.groups", "history.scope", "history.database", "history.allTime",
      "history.allStates", "history.anyDuration",
    ]
    for (button, key) in zip(controls, labels) {
      button.target = self
      button.action = #selector(filterChanged)
      button.setAccessibilityLabel(L(key))
      button.controlSize = .small
      button.toolTip = L(key)
      addSubview(button)
    }
    scope.selectItem(at: 1)
    addSubview(move)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let width = bounds.width
    move.box(222, 1, 176, 26)
    group.box(0, 1, 212, 26)
    let controls = [scope, database, when, outcome, duration].filter { !$0.isHidden }
    let gap: CGFloat = 10
    if !controls.isEmpty {
      let part = floor((width + gap) / CGFloat(controls.count)) - gap
      for (index, button) in controls.enumerated() {
        button.box(CGFloat(index) * (part + gap), 1, part, 26)
      }
    }
  }

  func configure(history: Bool, queries: [SavedQuery], canIncludeArchive: Bool) {
    self.history = history
    self.canIncludeArchive = canIncludeArchive
    group.isHidden = history
    move.isHidden = history
    scope.isHidden = !history || !canIncludeArchive
    for button in [database, when, outcome, duration] { button.isHidden = !history }
    if history {
      var seen = Set<Data>()
      databases = queries.compactMap(\.record?.database).filter {
        !$0.isEmpty && seen.insert(Data($0.utf8)).inserted
      }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
      database.removeAllItems()
      // NSMenu permits distinct names with identical display normalization.
      for name in [L("history.allDatabases")] + databases {
        database.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: ""))
      }
      let index = databases.firstIndex { SQL.sameName(filters.database, $0) }
      database.selectItem(at: index.map { $0 + 1 } ?? 0)
      if index == nil { filters.database = nil }
    } else {
      groups = Array(Set(queries.map(\.group).filter { !$0.isEmpty })).sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
      }
      group.removeAllItems()
      for name in [L("library.groups"), L("library.ungrouped")] + groups {
        group.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: ""))
      }
      if let currentGroup, !currentGroup.isEmpty, !groups.contains(currentGroup) {
        self.currentGroup = nil
      }
      group.selectItem(at: currentGroup.map { value in
        value.isEmpty ? 1 : (groups.firstIndex(of: value) ?? 0) + 2
      } ?? 0)
    }
    needsLayout = true
  }

  func selectGroup(_ name: String?) {
    currentGroup = name
  }

  func accepts(_ saved: SavedQuery, now: Date, tab: Set<UUID>) -> Bool {
    guard history else { return currentGroup == nil || currentGroup == saved.group }
    guard let record = saved.record else { return false }
    if (!canIncludeArchive || scope.indexOfSelectedItem == 0) && !tab.contains(record.id) { return false }
    return filters.accepts(record, now: now)
  }

  @objc private func filterChanged() {
    if history {
      let db = database.indexOfSelectedItem - 1
      filters.database = databases.indices.contains(db) ? databases[db] : nil
      filters.period = QueryHistoryFilter.Period(rawValue: when.indexOfSelectedItem) ?? .all
      let states = QueryRecord.State.allCases
      let index = outcome.indexOfSelectedItem - 1
      filters.state = states.indices.contains(index) ? states[index] : nil
      let durations = QueryHistoryFilter.durations
      let durationIndex = duration.indexOfSelectedItem
      filters.minimum = durations.indices.contains(durationIndex) ? durations[durationIndex] : 0
    } else {
      let index = group.indexOfSelectedItem
      currentGroup = index == 1 ? "" : (groups.indices.contains(index - 2) ? groups[index - 2] : nil)
    }
    changed?()
  }

  private func pickGroup() {
    let menu = NSMenu()
    menu.entry("library.newGroup", "folder.badge.plus") { [weak self] in
      guard let value = inputValue(
        L("library.newGroup"), detail: L("library.groupHelp"), placeholder: L("library.groupName"),
        action: L("ui.save"), symbol: "folder")
      else { return }
      self?.moveTo?(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    menu.divide()
    menu.entry("library.ungrouped", "tray") { [weak self] in self?.moveTo?("") }
    for group in groups {
      let option = CommandItem(group) { [weak self] in self?.moveTo?(group) }
      option.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
      menu.addItem(option)
    }
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: move.bounds.maxY), in: move)
  }
}
