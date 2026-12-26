import AppKit

enum CatalogSearchScope: Int, CaseIterable {
  case combined, databases, objects

  var caption: String {
    switch self {
    case .combined: return "browser.all"
    case .databases: return "browser.databases"
    case .objects: return "browser.objects"
    }
  }
}

/// In-memory search for SQLite and legacy helpers. A database match never
/// opens a second database or starts another directory scan.
struct CatalogHits {
  let databases: [Node]
  let groups: [[Node]]
  var objectCount: Int { groups.reduce(0) { $0 + $1.count } }

  init(databases: [Node], groups: [[Node]], query: String, scope: CatalogSearchScope) {
    self.databases = scope == .objects ? [] : CatalogPolicy.matches(databases, query: query)
    self.groups = scope == .databases ? [] : groups.map { CatalogPolicy.matches($0, query: query) }
  }
}

extension Workspace {
  func configureSearch() {
    let menu = NSMenu()
    for choice in CatalogSearchScope.allCases {
      let entry = NSMenuItem(
        title: L(choice.caption), action: #selector(selectSearchScope(_:)), keyEquivalent: "")
      entry.target = self
      entry.tag = choice.rawValue
      entry.state = searchScope == choice ? .on : .off
      menu.addItem(entry)
    }
    search.searchMenuTemplate = menu
    search.placeholderString = L(searchScope == .combined ? "browser.search" : searchScope.caption)
    search.setAccessibilityLabel(L(searchScope.caption))
    search.toolTip = L("browser.tip")
    search.setAccessibilityHelp(search.toolTip)
    sourceLabel.lineBreakMode = .byTruncatingMiddle
  }

  @objc private func selectSearchScope(_ sender: NSMenuItem) {
    if let scope = CatalogSearchScope(rawValue: sender.tag) { focusSearch(scope) }
  }

  func focusSearch(_ scope: CatalogSearchScope) {
    side.isHidden = false
    split.adjustSubviews()
    if searchScope != scope {
      searchScope = scope
      configureSearch()
      resetSearchLimits()
      performFilter()
    }
    window?.makeFirstResponder(search)
    search.selectText(nil)
  }

  func resetSearchLimits() {
    displayLimits = [CatalogPolicy.batch, CatalogPolicy.batch]
    databaseLimit = CatalogPolicy.batch
    searchReady = false
    pendingSearchActivation = nil
  }

  func updateSearchSummary(_ text: String = "") {
    databases.describe(database)
    let summary = search.stringValue.isEmpty ? "" : text
    sourceLabel.stringValue = summary
    sourceLabel.toolTip = summary.isEmpty ? nil : summary
    guard sourceLabel.isHidden != summary.isEmpty else { return }
    sourceLabel.isHidden = summary.isEmpty
    layoutPanels()
  }

  func useDatabase(_ name: String) {
    guard databaseNames.contains(where: { $0.utf8.elementsEqual(name.utf8) }),
      DatabaseScope.accepts(name, for: profile)
    else { return }
    if !search.stringValue.isEmpty {
      search.stringValue = ""
      searchScope = .combined
      configureSearch()
      resetSearchLimits()
      if database.utf8.elementsEqual(name.utf8) {
        performFilter()
        if let db = selectedDB, tree.row(forItem: db) >= 0 {
          tree.expandItem(db)
          tree.scrollRowToVisible(tree.row(forItem: db))
        }
        return
      }
    }
    guard !SQL.sameName(database, name), selectDatabaseItem(name) else { return }
    changeDB()
  }

  @discardableResult
  func selectDatabaseItem(_ name: String) -> Bool {
    guard
      let position = databases.itemArray.firstIndex(where: {
        SQL.sameName($0.title, name) && $0.isEnabled
      })
    else { return false }
    databases.selectItem(at: position)
    databases.describe(name)
    return true
  }

  func controlTextDidEndEditing(_ notification: Notification) {
    if notification.object as? NSControl === search { pendingSearchActivation = nil }
  }

  var canFinishSearch: Bool {
    guard let host = window, host.isKeyWindow, host.attachedSheet == nil, NSApp.modalWindow == nil,
      owner?.active === self, let field = search.currentEditor()
    else { return false }
    return host.firstResponder === field && (field as? NSTextView)?.hasMarkedText() != true
  }

  /// Return and down arrow are handled after the latest filter finishes.
  /// Leave input-method composition and all other editing to the field editor.
  func control(_ control: NSControl, textView: NSTextView, doCommandBy action: Selector) -> Bool {
    guard control === search, !textView.hasMarkedText(), !search.stringValue.isEmpty else {
      return false
    }
    if action == #selector(NSResponder.insertNewline(_:))
      || action == #selector(NSResponder.moveDown(_:))
    {
      let activate = action == #selector(NSResponder.insertNewline(_:))
      if searchReady && !(activate && directory?.awaitingExact == true) {
        selectFirstMatch(activate: activate)
      } else {
        pendingSearchActivation = activate
        if activate && directory != nil {
          filterID += 1
          performFilter()
          directory?.scheduleExact(immediate: true)
        }
      }
      return true
    }
    return false
  }

  func selectFirstMatch(activate: Bool) {
    guard searchReady, !search.stringValue.isEmpty, let root = server else { return }
    let db = root.children.first {
      searchScope != .objects && $0.kind == "database"
        && ($0 !== selectedDB || $0.searchTitle.contains(search.stringValue.lowercased()))
    }
    let objects = selectedDB?.children.filter { $0.kind == "group" }.flatMap(\.children) ?? []
    let exact = objects.first { $0.kind != "edge" && SQL.sameName($0.title, search.stringValue) }
    let object = objects.first { $0.kind != "edge" }
    guard let target = exact ?? db ?? object else {
      if catalogIncomplete { pendingSearchActivation = activate } else { NSSound.beep() }
      return
    }
    let row = tree.row(forItem: target)
    guard row >= 0 else { return }
    tree.selectRowIndexes([row], byExtendingSelection: false)
    tree.scrollRowToVisible(row)
    window?.makeFirstResponder(tree)
    if activate { activateObject(at: row) }
  }
}
