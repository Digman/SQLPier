#if SQLPIER_UPDATES
import AppKit
import Sparkle

/// Only the distribution build starts an updater. Sparkle requests a normal AppKit
/// quit, so close review, pending writes and independent service leases stay in App.
@MainActor final class SoftwareUpdates: NSObject, SPUUpdaterDelegate {
  static let shared = SoftwareUpdates()
  private lazy var controller = SPUStandardUpdaterController(
    startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
  private var updater: SPUUpdater { controller.updater }

  func start() { controller.startUpdater() }
  var canCheck: Bool { updater.canCheckForUpdates }
  func check() {
    if canCheck { controller.checkForUpdates(nil) }
  }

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

  func allowedChannels(for updater: SPUUpdater) -> Set<String> {
    includesBeta ? ["beta"] : []
  }

  func checkButton() -> NSButton {
    let button = NSButton(
      title: L("updates.check"), target: controller, action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)))
    button.bind(.enabled, to: updater, withKeyPath: #keyPath(SPUUpdater.canCheckForUpdates))
    return button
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
}
#endif
