import AppKit

/// Sort terms are chosen by index from the returned columns of one preview.
/// Only identifiers, never displayed labels or user-supplied SQL, enter ORDER BY.
struct TableSort: Equatable {
  struct Term: Equatable {
    let column: String
    var ascending: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.ascending == rhs.ascending && SQL.sameName(lhs.column, rhs.column)
    }
  }

  static let none = TableSort()
  private(set) var terms = [Term]()

  var clause: String {
    guard !terms.isEmpty else { return "" }
    return " ORDER BY "
      + terms.map {
        SQL.ident($0.column) + ($0.ascending ? " ASC" : " DESC")
      }.joined(separator: ", ")
  }

  func position(_ column: String) -> Int? {
    terms.firstIndex { SQL.sameName($0.column, column) }
  }

  func removing(_ column: String) -> Self {
    var result = self
    if let index = position(column) { result.terms.remove(at: index) }
    return result
  }

  /// Changing the direction of an existing column preserves its priority.
  /// Adding a sixth column replaces the lowest-priority term.
  func selecting(_ index: Int, from columns: [String], extending: Bool, ascending: Bool? = nil)
    -> Self
  {
    guard columns.indices.contains(index) else { return self }
    let column = columns[index]
    var result = self
    if let slot = position(column) {
      if ascending == nil && !terms[slot].ascending { return removing(column) }
      result.terms[slot].ascending = ascending ?? false
    } else {
      if !extending { result.terms.removeAll() }
      if result.terms.count == 5 { result.terms.removeLast() }
      result.terms.append(Term(column: column, ascending: ascending ?? true))
    }
    return result
  }
}

extension QueryPane {
  private func sortSource(_ column: NSTableColumn) -> (TablePreview, Int)? {
    guard let request = tableBar.interactiveRequest, previewActive, let page = tableSnapshot,
      page.request == request, let index = Int(column.identifier.rawValue),
      page.columns.indices.contains(index), preview.table.tableColumns.indices.contains(index),
      preview.table.tableColumns.contains(where: { $0 === column })
    else { return nil }
    return (page, index)
  }

  func sortTable(by column: NSTableColumn, extending: Bool) {
    guard let (page, index) = sortSource(column) else { return }
    applyTableSort(page.request.sort.selecting(index, from: page.columns, extending: extending))
  }

  private func applyTableSort(_ next: TableSort) {
    guard let request = tableBar.interactiveRequest, request.sort != next else { return }
    workspace?.owner?.selectFocus(preview.table)
    showSection("classic.table_data", refresh: true, tableSort: next)
  }

  func addClearTableSort(to menu: NSMenu) {
    guard let request = tableBar.interactiveRequest, !request.sort.terms.isEmpty else { return }
    let number = requestNumber
    menu.entry("tableSort.clear", "xmark") { [weak self] in
      guard let self, self.requestNumber == number, self.tableBar.interactiveRequest == request
      else { return }
      self.applyTableSort(.none)
    }
  }

  func tableSortMenu(for column: NSTableColumn, onHeader: Bool = true) -> NSMenu? {
    guard let (page, index) = sortSource(column) else { return nil }
    let number = requestNumber
    let sort = page.request.sort
    let name = page.columns[index]
    let slot = sort.position(name)
    let menu = NSMenu(title: L("tableSort.title"))
    func entry(_ key: String, _ ascending: Bool, extend: Bool = false) {
      let next = sort.selecting(index, from: page.columns, extending: extend, ascending: ascending)
      menu.entry(key, ascending ? "arrow.up" : "arrow.down") { [weak self] in
        self?.applyTableSort(next)
      }
      if next == sort { menu.items.last?.state = .on }
    }
    entry("grid.ascending", true)
    entry("grid.descending", false)
    if !sort.terms.isEmpty {
      menu.divide()
      if slot == nil {
        entry("tableSort.addAscending", true, extend: true)
        entry("tableSort.addDescending", false, extend: true)
      } else if sort.terms.count > 1 {
        menu.entry("tableSort.remove", "minus") { [weak self] in
          self?.applyTableSort(sort.removing(name))
        }
      }
      addClearTableSort(to: menu)
    }
    if onHeader { addColumnLayoutActions(to: menu, field: index) }
    menu.requireTarget { [weak self, weak column] in
      guard let self, let column, self.requestNumber == number else { return false }
      return self.sortSource(column) != nil
    }
    return menu
  }

  func updateTableHeaders(_ sort: TableSort) {
    for column in preview.table.tableColumns {
      guard let title = column.headerCell as? ColumnTitle else { continue }
      var label = column.title
      if let i = sort.position(column.title) {
        let ascending = sort.terms[i].ascending
        title.sortMark = (ascending ? "↑" : "↓") + String(i + 1)
        label += " · " + L(ascending ? "grid.ascending" : "grid.descending") + " \(i + 1)"
      } else {
        title.sortMark = nil
      }
      column.minWidth = 50
      column.headerToolTip = label + "\n" + L("tableSort.help")
      title.setAccessibilityLabel(label)
      title.setAccessibilityHelp(L("tableSort.help"))
    }
    preview.table.headerView?.needsDisplay = true
  }
}
