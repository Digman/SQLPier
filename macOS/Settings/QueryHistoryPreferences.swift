import AppKit

extension Settings {
  @objc func showQueryHistoryPreferences(_ sender: NSButton) {
    guard let window, window.attachedSheet == nil else { return }
    let sheet = NSWindow(contentViewController: QueryHistoryPreferences())
    sheet.styleMask = [.titled]
    sheet.title = L("history.preferences")
    window.beginSheet(sheet) { [weak sender] _ in
      sender?.title = L(QueryArchive.shared.enabled ? "history.enabled" : "history.disabled")
    }
  }
}

private final class QueryHistoryPreferences: NSViewController {
  private let archive = QueryArchive.shared
  private let keep = NSSwitch()
  private let count = label("", 12)
  private lazy var clear = NSButton(
    title: L("history.clearSaved"), target: self, action: #selector(clearAll))

  override func loadView() {
    let root = Panel(.windowBackgroundColor)
    root.frame = NSRect(x: 0, y: 0, width: 494, height: 314)
    view = root
    let card = SettingGroup(width: 454)
    keep.state = archive.enabled ? .on : .off
    card.row("history.persist", keep, width: 44, height: 44)
    card.frame.origin = NSPoint(x: 20, y: 250)
    let details = NSTextField(wrappingLabelWithString: L("history.privacy"))
    details.font = .systemFont(ofSize: 12)
    details.textColor = Design.muted
    details.box(23, 115, 448, 121)
    count.box(23, 83, 249, 21)
    clear.box(269, 77, 205, 32)
    let cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(close))
    cancel.box(254, 17, 106, 32)
    cancel.useLocalKey("\u{1b}")
    let save = NSButton(title: L("ui.save"), target: self, action: #selector(saveOptions))
    save.box(368, 17, 106, 32)
    save.useLocalKey("\r")
    root.add(card, details, count, clear, cancel, save)
    refresh()
  }

  private func refresh() {
    count.stringValue = L("history.savedCount", ["count": String(archive.count)])
    clear.isEnabled = archive.canClear
  }

  @objc private func clearAll() {
    guard archive.canClear else { return }
    guard CompactAlert(L("history.clearConfirm"), L("history.clearScope"),
      confirm: L("output.clear"), destructive: true).run() else { return }
    archive.clear()
    refresh()
  }

  @objc private func saveOptions() {
    archive.setEnabled(keep.state == .on)
    close()
  }

  @objc private func close() {
    if let sheet = view.window { sheet.sheetParent?.endSheet(sheet) }
  }
}
