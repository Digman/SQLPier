import AppKit

/// 附加授权与单行写入分开。接口缺失、字段不完整或版本不一致时不发起变更。
struct MCPOperations: Equatable {
  var processList: Bool
  var killQuery: Bool
  var exportResults: Bool

  init?(value: Any?) {
    guard let fields = value as? Object, fields.count == 3,
      let list = fields.strictFlag("processList"), let stop = fields.strictFlag("killQuery"),
      let export = fields.strictFlag("exportResults"), !stop || list else { return nil }
    processList = list
    killQuery = stop
    exportResults = export
  }

  var fields: Object {
    ["processList": processList, "killQuery": killQuery, "exportResults": exportResults]
  }
  var isEmpty: Bool { !processList && !killQuery && !exportResults }
  var labels: [String] {
    var names = [String]()
    if processList { names.append(L("access.processList")) }
    if killQuery { names.append(L("access.killQuery")) }
    if exportResults { names.append(L("access.exportResults")) }
    return names
  }

  static func current(_ p: Object) -> Self? {
    guard MCPLevel.current(p)?.supportsOperations == true,
      !p.str("id").isEmpty, p.strictFlag("readonly") != nil,
      MCPChange.hasValidRevisions(p) else { return nil }
    return Self(value: p["mcpOperations"])
  }

  func request(_ p: Object) -> Object? {
    guard let old = Self.current(p), old != self, !processList || !p.lite,
      !killQuery || (processList && !p.flag("readonly")) else { return nil }
    let expands = (processList && !old.processList) || (killQuery && !old.killQuery)
      || (exportResults && !old.exportResults)
    return ["op": "mcpOperations", "id": p.str("id"), "revision": p.num("revision"),
      "viewRevision": p.num("viewRevision"), "accessRevision": p.num("accessRevision"),
      "expected": old.fields, "operations": fields, "confirm": expands]
  }

  func verified(_ p: Object, _ receipt: Any, _ fresh: [Object]) -> Bool {
    let rows = fresh.filter { $0.str("id") == p.str("id") }
    guard let ack = receipt as? Object, rows.count == 1, let row = rows.first,
      row.strictInt("revision") == p.strictInt("revision"), row.strictInt("viewRevision") == p.strictInt("viewRevision"),
      MCPLevel.current(row) == MCPLevel.current(p), MCPChange.names(row).elementsEqual(MCPChange.names(p), by: SQL.sameName),
      Self.current(row) == self else { return false }
    let revision = p.num("accessRevision") + 1
    return ack.str("id") == p.str("id") && ack.strictInt("accessRevision") == revision
      && row.strictInt("accessRevision") == revision && Self(value: ack["mcpOperations"]) == self
  }
}

final class MCPOperationDialog: NSObject {
  private let profile: Object
  private var choice: MCPOperations
  private let processes = NSButton(checkboxWithTitle: L("access.processList"), target: nil, action: nil)
  private let stop = NSButton(checkboxWithTitle: L("access.killQuery"), target: nil, action: nil)
  private let export = NSButton(checkboxWithTitle: L("access.exportResults"), target: nil, action: nil)
  private let dialog: FormDialog

  init(_ p: Object, current: MCPOperations) {
    profile = p
    choice = current
    let content = Panel(.clear)
    content.box(0, 0, 492, 92)
    dialog = FormDialog(L("access.operations"), MCPAccess.identity(p) + "\n\n" + L("access.operationsHelp"),
      confirm: L("access.saveOperations"), content: content, symbol: "lock.shield")
    super.init()
    processes.state = current.processList ? .on : .off
    processes.isEnabled = !p.lite
    stop.state = current.killQuery ? .on : .off
    export.state = current.exportResults ? .on : .off
    for (index, check) in [processes, stop, export].enumerated() {
      check.box(0, 66 - CGFloat(index) * 32, content.bounds.width, 24)
      check.target = self
      check.action = #selector(update)
      check.setAccessibilityLabel(check.title)
      content.addSubview(check)
    }
    dialog.panel.defaultButtonCell = dialog.cancel.cell as? NSButtonCell
    dialog.panel.initialFirstResponder = dialog.cancel
    dialog.panel.recalculateKeyViewLoop()
    update()
  }

  @objc private func update() {
    choice.processList = processes.state == .on
    stop.isEnabled = choice.processList && !profile.flag("readonly")
    if !stop.isEnabled { stop.state = .off }
    choice.killQuery = stop.state == .on
    choice.exportResults = export.state == .on
    dialog.apply.isEnabled = choice.request(profile) != nil
  }

  func run() -> MCPOperations? {
    guard dialog.run(), dialog.apply.isEnabled else { return nil }
    return choice
  }
}
