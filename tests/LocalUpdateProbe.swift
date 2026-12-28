// Headless host for the real Sparkle delegate. Never present a dialog or open a URL.
import AppKit
#if SQLPIER_UPDATES
import Sparkle
#endif

enum InterfaceType { static let body: CGFloat = 13 }
enum Preferences { static let storage = UserDefaults.standard }
func label(_ text: String, _ size: CGFloat) -> NSTextField { NSTextField(labelWithString: text) }
func L(_ key: String, _ args: [String: String] = [:]) -> String {
  key + (args["version"].map { " " + $0 } ?? "")
}

@MainActor func notice(_ title: String, _ info: String) {
  #if SQLPIER_UPDATES
    let label = SoftwareUpdates.shared.lastCheckLabel()
    guard let updater = label.infoForBinding(.value)?[.observedObject] as? SPUUpdater,
      updater.lastUpdateCheckDate != nil else { exit(2) }
  #endif
  print(title, info)
  exit(0)
}

@MainActor func alert(_ title: String, _ info: String, confirm: String) -> Bool {
  notice(title, info + " " + confirm)
  return false
}

@main struct LocalUpdateProbe {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let updates = SoftwareUpdates.shared
    #if SQLPIER_UPDATES
      let automatic = CommandLine.arguments.contains("automatic")
      Preferences.storage.register(defaults: [
        "updates.beta": CommandLine.arguments.contains("beta"),
        "SUEnableAutomaticChecks": automatic,
      ])
      updates.start()
      precondition(updates.automatic == automatic)
      if automatic {
        let field = updates.lastCheckLabel()
        let updater = field.infoForBinding(.value)?[.observedObject] as! SPUUpdater
        updater.checkForUpdatesInBackground()
      } else {
        checkNow(updates)
      }
    #else
      checkNow(updates)
    #endif
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 7))
    exit(3)
  }

  @MainActor static func checkNow(_ updates: SoftwareUpdates) {
    let button = updates.checkButton()
    guard updates.canCheck, button.isEnabled, button.sendAction(button.action, to: button.target)
    else { exit(4) }
  }
}
