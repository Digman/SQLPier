import AppKit

/// 管理页只在点击时访问官方目录。读取本机状态不改变悬停开关，也不触发联网。
@MainActor final class IPRegionManager: NSObject {
  let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 528, height: 308),
    styleMask: [.titled], backing: .buffered, defer: false)
  private let destination: URL
  private let version = label("", 13, .medium), size = label("", 13), modified = label("", 13)
  private let status = NSTextField(wrappingLabelWithString: "")
  private lazy var folder = NSButton(title: L("ip.reveal"), target: self, action: #selector(reveal))
  private lazy var close = NSButton(title: L("ui.close"), target: self, action: #selector(dismiss))
  private(set) lazy var action = NSButton(title: L("ip.check"), target: self, action: #selector(checkOrUpdate))
  private var local: IPRegionStore.Details?
  private var candidate: (version: IPRegionVersion, target: IPRegionTarget)?
  private var task: Task<Void, Never>?

  init(destination: URL) {
    self.destination = destination
    super.init()
    panel.isReleasedWhenClosed = false
    panel.title = L("ip.library")
    let root = Panel(.windowBackgroundColor)
    root.frame = panel.contentLayoutRect
    panel.contentView = root
    let title = label(L("ip.library"), InterfaceType.panelTitle, .semibold)
    title.box(20, 268, 488, 23)
    let card = SettingGroup(width: 488)
    for (key, value) in [("ip.version", version), ("ip.size", size), ("ip.modified", modified)] {
      value.alignment = .right
      value.isSelectable = true
      card.row(key, value, width: 312, height: 34)
    }
    card.frame.origin = NSPoint(x: 20, y: 154)
    status.font = InterfaceType.actionFont
    status.box(23, 110, 482, 34)
    status.setAccessibilityRole(.staticText)
    let note = NSTextField(wrappingLabelWithString: L("ip.about"))
    note.font = .systemFont(ofSize: 12)
    note.textColor = Design.muted
    note.box(23, 60, 482, 48)
    close.useLocalKey("\u{1b}")
    let row = DialogActions(width: root.bounds.width, centerY: 28)
    row.leading([(folder, 148)])
    row.trailing([(close, 98), (action, 182)])
    action.bezelColor = Design.primary
    root.add(title, card, status, note, folder, close, action)
    show(nil, message: L("ip.reading"))
    action.isEnabled = false
    folder.isEnabled = false
  }

  func present(in window: NSWindow) {
    window.beginSheet(panel) { [self] _ in task?.cancel() }
    let url = IPRegionFile.installed(at: destination)
    task = Task { [weak self] in
      let result = await Self.localDetails(url)
      guard let self, !Task.isCancelled, panel.sheetParent != nil else { return }
      task = nil
      switch result {
      case .success(let details): show(details, message: L("ip.installed"))
      case .failure(IPRegionFailure.missing): show(nil, message: L("ip.missing"))
      case .failure: show(nil, message: L("ip.damaged"), error: true)
      }
    }
  }

  nonisolated private static func localDetails(_ url: URL) async -> Result<IPRegionStore.Details, Error> {
    Result { try IPRegionStore(url: url).prepare(progress: Progress(totalUnitCount: 1)) }
  }

  func show(_ details: IPRegionStore.Details?, message: String, error: Bool = false) {
    local = details
    candidate = nil
    version.stringValue = details?.version.label ?? "—"
    size.stringValue = details?.version.sizeLabel ?? "—"
    let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: Language.current.locale))
    modified.stringValue = details?.modified.formatted(format) ?? "—"
    status.stringValue = message
    status.textColor = error ? .systemRed : Design.text
    status.toolTip = message
    folder.isEnabled = FileManager.default.fileExists(atPath: destination.deletingLastPathComponent().path)
    action.title = L("ip.check")
    action.isEnabled = true
    close.title = L("ui.close")
  }

  func checked(_ latest: IPRegionVersion, target: IPRegionTarget) {
    if local?.version.matches(latest) == true {
      show(local, message: L("ip.current"))
      return
    }
    show(local, message: L("ip.available", ["version": latest.label, "size": latest.sizeLabel]))
    candidate = (latest, target)
    action.title = L(local == nil ? "ip.download" : "ip.update")
  }

  @objc private func checkOrUpdate() {
    guard task == nil, panel.sheetParent != nil, panel.attachedSheet == nil, previewFolder == nil else { return }
    if let candidate {
      action.isEnabled = false
      IPDownloadSheet(version: candidate.version).begin(in: panel, target: candidate.target) { [weak self] result in
        guard let self else { return }
        switch result {
        case .success(let store):
          if IPRegionSettings.current != nil { IPRegionSettings.select(store) }
          let details = try? store.prepare(progress: Progress(totalUnitCount: 1))
          show(details, message: L("ip.updated"))
        case .failure(is CancellationError): show(local, message: L("ip.cancelled"))
        case .failure(IPRegionFailure.changed): show(nil, message: L("ip.changed"), error: true)
        case .failure(IPRegionFailure.incompatible): show(local, message: L("ip.incompatible"), error: true)
        case .failure(IPRegionFailure.rateLimited): show(local, message: L("ip.rateLimited"), error: true)
        case .failure: show(local, message: L("ip.updateFailed"), error: true)
        }
      }
      return
    }
    show(local, message: L("ip.checking"))
    action.isEnabled = false
    close.title = L("ui.cancel")
    let url = destination
    task = Task { [weak self] in
      do {
        let latest = try await IPRegionDownload.latest()
        try Task.checkCancellation()
        guard let target = try? IPRegionTarget(url) else { throw IPRegionFailure.changed }
        let result = await Self.localDetails(target.installed)
        try target.check()
        guard let self, !Task.isCancelled, panel.sheetParent != nil else { return }
        task = nil
        local = try? result.get()
        checked(latest, target: target)
      } catch {
        guard let self, !Task.isCancelled, panel.sheetParent != nil else { return }
        task = nil
        switch error {
        case IPRegionFailure.rateLimited: show(local, message: L("ip.rateLimited"), error: true)
        case IPRegionFailure.changed: show(nil, message: L("ip.changed"), error: true)
        default: show(local, message: L("ip.checkFailed"), error: true)
        }
      }
    }
  }

  @objc private func dismiss() {
    guard panel.attachedSheet == nil else { return }
    task?.cancel()
    panel.sheetParent?.endSheet(panel)
  }

  @objc private func reveal() {
    guard previewFolder == nil else { return }
    let url = IPRegionFile.installed(at: destination)
    let directory = url.deletingLastPathComponent()
    guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
      values.isDirectory == true, values.isSymbolicLink != true else {
      status.stringValue = L("ip.folderMissing")
      return
    }
    NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: url.path) ? url : directory])
  }
}
