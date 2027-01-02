import AppKit

/// A single native combo box for a name list. In large schemas the data source
/// is queried only for the visible rows, with no NSMenuItem per table.
final class SchemaNamePicker: NSObject, NSComboBoxDataSource, NSComboBoxDelegate {
  enum Objects { case tables, views, both }
  let control = NSComboBox()
  var select: ((String) -> Void)?
  var changed: (() -> Void)?
  private(set) var names = [String]()
  private var changing = false
  private var committed: String?
  private var composing: Bool { (control.currentEditor() as? NSTextView)?.hasMarkedText() == true }
  private let source: TableTarget?
  private let objects: Objects
  private var suggestionID = 0
  private var initial = [String]()

  init(_ title: String, names: [String] = [], source: TableTarget? = nil, objects: Objects = .tables) {
    self.source = source
    self.objects = objects
    super.init()
    control.font = InterfaceType.actionFont
    control.setAccessibilityLabel(title)
    control.placeholderString = title
    control.completes = true
    control.usesDataSource = true
    control.dataSource = self
    control.delegate = self
    control.target = self
    control.action = #selector(enter)
    control.numberOfVisibleItems = 14
    update(names)
  }

  func update(_ names: [String]) {
    initial = names
    show(names)
  }

  private func show(_ names: [String]) {
    let text = control.stringValue
    changing = true
    self.names = names
    control.reloadData()
    if !SQL.sameName(control.stringValue, text) { control.stringValue = text }
    changing = false
  }

  @objc private func enter() {
    let name = control.stringValue
    guard !changing, !composing, !name.isEmpty, !SQL.sameName(committed, name) else { return }
    suggestionID += 1
    committed = name
    select?(name)
  }

  func allowResubmission() { committed = nil }

  func reset(_ name: String) {
    suggestionID += 1
    changing = true
    control.stringValue = name
    committed = name.isEmpty ? nil : name
    changing = false
  }

  func controlTextDidChange(_ event: Notification) {
    guard !changing else { return }
    suggestionID += 1
    guard !composing else { return }
    if !SQL.sameName(committed, control.stringValue) { committed = nil }
    changed?()
    guard let source, let ws = source.workspace, let directory = ws.directory,
      SQL.sameName(source.database, ws.database) else { return }
    let query = control.stringValue, ticket = suggestionID
    if query.isEmpty { show(initial); return }
    guard directory.hasPartialList, CatalogDirectory.validName(query) else { return }
    directory.suggest(query, valid: { [weak self, weak ws, weak directory] in
      guard let self, let ws, ws.directory === directory, ws.current === source.tab else { return false }
      return ticket == self.suggestionID && !self.composing && SQL.sameName(self.control.stringValue, query)
    }) { [weak self] tables, views in
      guard let self else { return }
      switch self.objects {
      case .tables: self.show(tables.filter { $0.kind == "table" }.map(\.title))
      case .views: self.show(views.filter { $0.kind == "view" }.map(\.title))
      case .both: self.show((tables + views).map(\.title))
      }
    }
  }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    let i = control.indexOfSelectedItem
    guard !changing, !composing, names.indices.contains(i) else { return }
    control.stringValue = names[i]
    enter()
  }
  func numberOfItems(in comboBox: NSComboBox) -> Int { names.count }
  func comboBox(_ comboBox: NSComboBox, objectValueForItemAt index: Int) -> Any? {
    names.indices.contains(index) ? names[index] : nil
  }
  func comboBox(_ comboBox: NSComboBox, indexOfItemWithStringValue string: String) -> Int {
    names.firstIndex(where: { SQL.sameName($0, string) }) ?? NSNotFound
  }
  func comboBox(_ comboBox: NSComboBox, completedString string: String) -> String? {
    guard !composing, !string.isEmpty else { return nil }
    return names.first { $0.range(of: string, options: [.anchored, .caseInsensitive]) != nil }
  }
}
