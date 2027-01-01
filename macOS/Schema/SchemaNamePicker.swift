import AppKit

/// A single native combo box for a name list. In large schemas the data source
/// is queried only for the visible rows, with no NSMenuItem per table.
final class SchemaNamePicker: NSObject, NSComboBoxDataSource, NSComboBoxDelegate {
  let control = NSComboBox()
  var select: ((String) -> Void)?
  var changed: (() -> Void)?
  private(set) var names = [String]()
  private var changing = false
  private var committed: String?

  init(_ title: String, names: [String] = []) {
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
    let text = control.stringValue
    changing = true
    self.names = names
    control.reloadData()
    control.stringValue = text
    changing = false
  }

  @objc private func enter() {
    let name = control.stringValue
    guard !changing, !name.isEmpty, !SQL.sameName(committed, name) else { return }
    committed = name
    select?(name)
  }

  func allowResubmission() { committed = nil }

  func reset(_ name: String) {
    changing = true
    control.stringValue = name
    committed = name.isEmpty ? nil : name
    changing = false
  }

  func controlTextDidChange(_ event: Notification) {
    guard !changing else { return }
    if !SQL.sameName(committed, control.stringValue) { committed = nil }
    changed?()
  }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    let i = control.indexOfSelectedItem
    guard !changing, names.indices.contains(i) else { return }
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
    guard !string.isEmpty else { return nil }
    return names.first { $0.range(of: string, options: [.anchored, .caseInsensitive]) != nil }
  }
}
