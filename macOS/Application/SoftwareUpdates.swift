#if SQLPIER_UPDATES || SQLPIER_LOCAL
import AppKit
#if SQLPIER_UPDATES
import Sparkle
#endif

@MainActor final class SoftwareUpdates: NSObject {
  static let shared = SoftwareUpdates()

  #if SQLPIER_UPDATES
    private lazy var controller = SPUStandardUpdaterController(
      startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    private var updater: SPUUpdater { controller.updater }
    private(set) var unavailable: (title: String, detail: String)?

    func start() {
      do { try updater.start() }
      catch { unavailable = (L("updates.configurationError"), L("updates.startFailed")) }
    }

    var canCheck: Bool { unavailable != nil || updater.canCheckForUpdates }
    var automatic: Bool {
      get { updater.automaticallyChecksForUpdates }
      set { updater.automaticallyChecksForUpdates = newValue }
    }

    var includesBeta: Bool {
      get { Preferences.storage.bool(forKey: "updates.beta") }
      set {
        Preferences.storage.set(newValue, forKey: "updates.beta")
        updater.resetUpdateCycleAfterShortDelay()
      }
    }

    func lastCheckLabel() -> NSTextField {
      let field = label("", InterfaceType.body)
      field.alignment = .right
      field.textColor = .secondaryLabelColor
      let format = DateFormatter()
      format.dateStyle = .medium
      format.timeStyle = .short
      format.doesRelativeDateFormatting = true
      field.formatter = format
      field.bind(
        .value, to: updater, withKeyPath: #keyPath(SPUUpdater.lastUpdateCheckDate),
        options: [.nullPlaceholder: L("updates.never")])
      return field
    }

    #if SQLPIER_LOCAL
      private var requested = false
      private var candidate: String?
    #endif
  #else
    var unavailable: (title: String, detail: String)? { (L("updates.notConfigured"), L("updates.setup")) }
    var canCheck: Bool { true }
  #endif

  @objc func check() {
    if let unavailable {
      notice(unavailable.title, unavailable.detail)
      return
    }
    #if SQLPIER_UPDATES
      guard canCheck else { return }
      #if SQLPIER_LOCAL
        requested = true
        updater.checkForUpdateInformation()
      #else
        controller.checkForUpdates(nil)
      #endif
    #endif
  }

  func checkButton() -> NSButton {
    let button = NSButton(title: L("updates.check"), target: self, action: #selector(check))
    #if SQLPIER_UPDATES
      if unavailable == nil {
        button.bind(.enabled, to: updater, withKeyPath: #keyPath(SPUUpdater.canCheckForUpdates))
      }
    #endif
    return button
  }
}

#if SQLPIER_UPDATES
extension SoftwareUpdates: SPUUpdaterDelegate {
  func feedURLString(for updater: SPUUpdater) -> String? {
    Bundle.main.infoDictionary?["SUFeedURL"] as? String
  }

  func allowedChannels(for updater: SPUUpdater) -> Set<String> {
    includesBeta ? ["beta"] : []
  }

  #if SQLPIER_LOCAL
    // Reject the installer-capable drivers before they can resume a previous download.
    // Sparkle still owns the schedule. Each scheduled check becomes one signed feed probe.
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
      guard updateCheck == .updateInformation else {
        throw NSError(
          domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue),
          userInfo: [NSLocalizedDescriptionKey: L("updates.checkOnly")])
      }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
      guard let current = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
        let installed = Int(current), let next = Int(item.versionString), next > installed
      else { return }
      candidate = item.displayVersionString
    }

    func updater(
      _ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?
    ) {
      if updateCheck == .updatesInBackground && automatic {
        updater.checkForUpdateInformation()
        return
      }
      guard updateCheck == .updateInformation else { return }
      let manual = requested
      let version = candidate
      requested = false
      candidate = nil
      if let version, error == nil {
        if alert(L("updates.available", ["version": version]), L("updates.manual"), confirm: L("updates.releases")),
          let url = URL(string: "https://github.com/Digman/SQLPier/releases") {
          NSWorkspace.shared.open(url)
        }
      } else if manual {
        let status = error as NSError?
        let noUpdate = status?.domain == SUSparkleErrorDomain && status?.code == Int(SUError.noUpdateError.rawValue)
        notice(L("updates.title"), L(noUpdate ? "updates.noMatch" : "updates.checkFailed"))
      }
    }
  #endif
}
#endif
#endif
