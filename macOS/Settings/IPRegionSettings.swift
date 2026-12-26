import AppKit

/// 主线程持有开关状态。悬停只拿到已启用的本地读取器，不能发起下载。
@MainActor enum IPRegionSettings {
  private(set) static var current: IPRegionStore? =
    previewFolder == nil && Preferences.storage.bool(forKey: "ip.region") ? IPRegionStore() : nil

  static func select(_ store: IPRegionStore?) {
    current = store
    if previewFolder == nil { Preferences.storage.set(store != nil, forKey: "ip.region") }
    for window in (NSApp.delegate as? App)?.windows ?? [] {
      for ws in window.workspaces { ws.tabs.forEach { $0.cellHover.dismiss() } }
    }
  }
}

extension Settings {
  private var ipDestination: URL? {
    #if SQLPIER_UI_TESTS
      if previewFolder != nil {
        return ProcessInfo.processInfo.environment["SQLPIER_TEST_IP_FILE"].map { URL(fileURLWithPath: $0) }
      }
    #endif
    return IPRegionFile.location
  }

  @objc func manageIPRegion() {
    guard let window, window.attachedSheet == nil else { return }
    guard let destination = ipDestination else { return }
    IPRegionManager(destination: destination).present(in: window)
  }

  @objc func changeIPRegion(_ sender: NSSwitch) {
    guard let window, window.attachedSheet == nil else { return }
    if sender.state == .off {
      IPRegionSettings.select(nil)
      return
    }
    sender.state = .off
    guard let destination = ipDestination else { return }
    guard let target = try? IPRegionTarget(destination) else { notice(L("ip.invalid")); return }
    let store = IPRegionStore(url: target.installed)
    sender.isEnabled = false
    DispatchQueue.global(qos: .userInitiated).async { [weak sender, weak window] in
      let ready = (try? store.prepare(progress: Progress(totalUnitCount: 1))) != nil
      DispatchQueue.main.async { [weak sender, weak window] in
        guard let sender else { return }
        sender.isEnabled = true
        guard let window, sender.window === window, window.isVisible, window.attachedSheet == nil else { return }
        guard (try? target.check()) != nil else { notice(L("ip.changed")); return }
        if ready {
          IPRegionSettings.select(store)
          sender.state = .on
          return
        }
        guard previewFolder == nil, alert(L("ip.confirm"), L("ip.source"), confirm: L("ip.install")),
          sender.window === window, window.isVisible, window.attachedSheet == nil else { return }
        IPDownloadSheet().begin(in: window, target: target) { [weak sender] result in
          switch result {
          case .success(let store):
            IPRegionSettings.select(store)
            sender?.state = .on
          case .failure(is CancellationError): break
          case .failure(IPRegionFailure.changed): notice(L("ip.changed"))
          case .failure: notice(L("ip.failed"), L("ip.retry"))
          }
        }
      }
    }
  }
}

@MainActor final class IPDownloadSheet: NSObject {
  let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 438, height: 94),
    styleMask: [.titled], backing: .buffered, defer: false)
  let download: IPRegionDownload
  private var result: Result<IPRegionStore, Error> = .failure(CancellationError())
  private let message = label("", 13, .medium)
  private let bar = NSProgressIndicator()
  private var task: Task<Void, Never>?
  private var timer: Timer?
  private lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(stop))

  init(version: IPRegionVersion = .original) {
    download = IPRegionDownload(version: version)
    super.init()
    panel.isReleasedWhenClosed = false
    let root = Panel(.windowBackgroundColor)
    root.frame = panel.contentLayoutRect
    panel.contentView = root
    message.box(20, 49, 396, 21)
    bar.style = .bar
    bar.isIndeterminate = false
    bar.box(20, 25, 278, 12)
    bar.setAccessibilityLabel(L("ip.region"))
    cancel.useLocalKey("\u{1b}")
    DialogActions(width: panel.contentLayoutRect.width, centerY: 30).trailing([(cancel, 100)])
    panel.contentView?.add(message, bar, cancel)
    update()
  }

  func update() {
    let percent = Int(download.progress.fractionCompleted * 100)
    bar.doubleValue = Double(percent)
    message.stringValue = percent == 100 ? L("ip.verify") : L("ip.progress", ["percent": String(percent)])
  }

  @objc func stop() {
    guard cancel.isEnabled else { return }
    cancel.isEnabled = false
    download.progress.cancel()
    task?.cancel()
  }

  func begin(in window: NSWindow, target: IPRegionTarget,
    completion: @escaping (Result<IPRegionStore, Error>) -> Void) {
    window.beginSheet(panel) { [self] _ in completion(result) }
    timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.update() }
    }
    task = Task { [self] in
      var response = NSApplication.ModalResponse.cancel
      do {
        let store = try await download.install(at: target.destination, checked: target) { [self] in
          guard !Task.isCancelled, cancel.isEnabled, panel.sheetParent === window else { throw CancellationError() }
          cancel.isEnabled = false
          timer?.invalidate()
          bar.doubleValue = 100
          message.stringValue = L("ip.saving")
        }
        result = .success(store)
        response = .OK
      } catch {
        if !Task.isCancelled {
          result = .failure(error)
          response = .abort
        }
      }
      timer?.invalidate()
      timer = nil
      task = nil
      panel.sheetParent?.endSheet(panel, returnCode: response)
    }
  }
}
