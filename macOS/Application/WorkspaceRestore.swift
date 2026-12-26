import AppKit
import CryptoKit

/// A saved connection ID survives edits. Record the destination separately
/// without exporting usernames, hosts, SSH aliases or paths. This comparison
/// is a change indicator, never authorization to run a saved statement.
struct WorkspaceBinding: Codable, Equatable {
  let engine: String
  let target: Data
  let environment: String

  static func kind(_ p: Object) -> String {
    p.str("id") == "demo" ? "demo" : (p.lite ? "sqlite" : "mysql")
  }

  init(_ profile: Object) {
    let fields: [String]
    engine = Self.kind(profile)
    if profile.str("id") == "demo" {
      fields = []
    } else if profile.lite {
      fields = [profile.str("sqlite")]
    } else {
      fields = [profile.str("host"), String(profile.num("port")), profile.str("user"),
                profile.str("ssh"), profile.str("database")]
    }
    environment = profile.str("environment")
    var bytes = Data()
    for field in [engine] + fields {
      bytes.append(contentsOf: "\(field.utf8.count):".utf8)
      bytes.append(contentsOf: field.utf8)
    }
    target = Data(SHA256.hash(data: bytes))
  }
}

/// Plan all destinations before opening any tabs. The connection library can
/// change while the dialog or the unsaved-edits confirmation is on screen.
struct WorkspaceRestore {
  typealias Entry = MainWindow.SavedWorkspace
  enum Change { case legacy, missing, locked, incompatible, target, environment }

  struct Choice {
    let entry: Entry
    let change: Change?
    let candidates: [Object]
    let initial: Int?

    init(_ item: Entry, profiles: [Object]) {
      entry = item
      let original = profiles.first { $0.str("id") == item.profile }
      func compatible(_ p: Object) -> Bool {
        guard !p.flag("locked"), !p.str("id").isEmpty else { return false }
        if let binding = item.binding {
          guard binding.engine == WorkspaceBinding.kind(p) else { return false }
        } else if let original, original.lite != p.lite { return false }
        return (p.str("id") == "demo") == (item.profile == "demo")
          && item.tabs.allSatisfy { DatabaseScope.accepts($0.database, for: p) }
      }
      if let original {
        if original.flag("locked") { change = .locked }
        else if !compatible(original) { change = .incompatible }
        else if let binding = item.binding {
          let current = WorkspaceBinding(original)
          if binding.target != current.target { change = .target }
          else if binding.environment != current.environment { change = .environment }
          else {
            change = nil
            candidates = [original]
            initial = 0
            return
          }
        } else { change = .legacy }
      } else { change = .missing }
      candidates = profiles.filter(compatible)
      initial = candidates.firstIndex { $0.str("id") == item.profile }
    }
  }

  let choices: [Choice]
  init(_ items: [Entry], profiles: [Object]) {
    choices = items.map { Choice($0, profiles: profiles) }
  }

  /// Revalidate only destinations actually selected, so a concurrent edit to
  /// an unrelated connection cannot invalidate this restore.
  func destinations(_ selection: [Int], current: [Object]) throws -> [Object] {
    guard selection.count == choices.count else { throw PierError(L("menu.invalidSession")) }
    return try zip(choices, selection).map { choice, index in
      guard choice.candidates.indices.contains(index) else { throw PierError(L("menu.invalidSession")) }
      let approved = choice.candidates[index]
      guard let p = current.first(where: { $0.str("id") == approved.str("id") }),
        !p.flag("locked"), p.num("revision") == approved.num("revision"),
        p.flag("readonly") == approved.flag("readonly"),
        WorkspaceBinding(p) == WorkspaceBinding(approved),
        choice.entry.tabs.allSatisfy({ DatabaseScope.accepts($0.database, for: p) })
      else { throw PierError(L("restore.changedAgain")) }
      return p
    }
  }
}

extension MainWindow {
  func reviewWorkspace(_ items: [SavedWorkspace]) {
    guard !restoringWorkspace, canRestoreWorkspace else { return }
    restoringWorkspace = true
    let manager = embedded
    let editor = manager?.editor
    func failed(_ error: Error) {
      restoringWorkspace = false
      notice(L("ui.open_failed"), error.localizedDescription)
    }
    reloadProfiles(onError: failed) { [weak self] in
      guard let self else { return }
      let plan = WorkspaceRestore(items, profiles: self.profiles)
      guard self.canRestoreWorkspace, self.embedded === manager, manager?.editor === editor,
        let selected = plan.review(), manager?.canSwitch() != false
      else { self.restoringWorkspace = false; return }
      let revision = editor?.editRevision
      let approved: [Object]
      do { approved = try plan.destinations(selected, current: self.profiles) }
      catch { failed(error); return }
      // Acquire every binding before changing any window. A cancelled or stale
      // review drops all the temporary owners without starting a single query.
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let result = Result {
          try approved.map { profile -> WorkspaceConnection? in
            profile.str("id") == "demo" ? nil : try WorkspaceConnection.bind(profile)
          }
        }
        DispatchQueue.main.async {
          guard let self else { return }
          self.reloadProfiles(onError: failed) { [weak self] in
            guard let self else { return }
            defer { self.restoringWorkspace = false }
            guard self.canRestoreWorkspace, self.embedded === manager, manager?.editor === editor,
              editor?.editRevision == revision else { return }
            do {
              let targets = try plan.destinations(selected, current: self.profiles)
              self.openReviewedWorkspace(items, profiles: targets, bindings: try result.get())
            } catch { failed(error) }
          }
        }
      }
    }
  }

  private var canRestoreWorkspace: Bool {
    guard let app = NSApp.delegate as? App else { return false }
    return !app.terminating && app.windows.contains { $0 === self }
      && !transferring && window?.attachedSheet == nil
      && embedded?.busy != true && embedded?.editor?.testing != true
      && embedded?.editor?.uncertain != true
  }
}

extension WorkspaceRestore {
  func review() -> [Int]? {
    if choices.allSatisfy({ $0.change == nil }) {
      let names = choices.compactMap { $0.candidates.first?.str("name") }
      guard alert(L("menu.openSession"), names.joined(separator: "\n"), confirm: L("ui.open"))
      else { return nil }
      return choices.map { _ in 0 }
    }
    return WorkspaceReview(self).run()
  }
}

/// A single review covers the whole file. Never silently pick the first
/// available profile for a missing, locked or out-of-scope destination.
final class WorkspaceReview: NSObject {
  let plan: WorkspaceRestore
  let dialog: FormDialog
  private(set) var selection: [Int]
  private var details: [NSTextField] = []
  private var pickers: [NSPopUpButton] = []

  init(_ plan: WorkspaceRestore) {
    self.plan = plan
    selection = plan.choices.map { $0.initial ?? -1 }
    let form = Form(600)
    let row: CGFloat = 82
    form.frame.size.height = CGFloat(plan.choices.count) * row
    let legacy = plan.choices.contains { $0.entry.binding == nil }
    let info = L("restore.info") + (legacy ? " " + L("restore.legacyHint") : "")
    dialog = FormDialog(L("restore.title"), info, confirm: L("ui.open"), content: form,
      symbol: "arrow.triangle.branch")
    super.init()
    for (i, choice) in plan.choices.enumerated() {
      let y = CGFloat(i) * row
      let names = choice.entry.tabs.map(\.database).filter { !$0.isEmpty }
      let database = names.first.map { String($0.prefix(80)) } ?? ""
      let summary = L("restore.workspace", [
        "index": String(i + 1), "count": String(choice.entry.tabs.count)])
      let title = label([summary, database].filter { !$0.isEmpty }.joined(separator: " · "), 12, .semibold)
      title.box(2, y + 7, 262, 18)
      title.toolTip = title.stringValue
      let reason = label(Self.reason(choice), 11, .medium)
      reason.textColor = choice.change == nil ? Design.muted : Design.accent
      reason.box(2, y + 30, 262, 18)
      reason.toolTip = reason.stringValue
      let picker = popup([])
      picker.tag = i
      picker.autoenablesItems = false
      picker.target = self
      picker.action = #selector(change(_:))
      picker.setAccessibilityLabel(title.stringValue + " · " + reason.stringValue)
      if choice.initial == nil {
        picker.addItem(withTitle: L(choice.candidates.isEmpty ? "restore.none" : "restore.choose"))
        picker.lastItem?.tag = -1
        picker.lastItem?.isEnabled = false
      }
      for (index, p) in choice.candidates.enumerated() {
        let item = NSMenuItem(title: p.str("name") + " · " + profileLabel(p.str("environment")),
                              action: nil, keyEquivalent: "")
        item.tag = index
        item.toolTip = Self.address(p)
        picker.menu?.addItem(item)
      }
      picker.selectItem(withTag: selection[i])
      picker.isEnabled = choice.change != nil && !choice.candidates.isEmpty
      picker.box(274, y + 9, form.width - 274, 28)
      let detail = label("", 11)
      detail.textColor = Design.muted
      detail.lineBreakMode = .byTruncatingMiddle
      detail.box(2, y + 52, form.width - 4, 18)
      details.append(detail)
      pickers.append(picker)
      form.add(title, reason, picker, detail)
      if i > 0 {
        let rule = Panel(Design.rule)
        rule.box(0, y, form.width, 1)
        form.addSubview(rule)
      }
      update(i)
    }
    dialog.panel.initialFirstResponder = pickers.first { $0.isEnabled }
  }

  private static func reason(_ choice: WorkspaceRestore.Choice) -> String {
    switch choice.change {
    case .legacy: return L("restore.legacy")
    case .missing: return L("restore.missing")
    case .locked: return L("restore.locked")
    case .incompatible: return L("restore.incompatible")
    case .target: return L("restore.target")
    case .environment: return L("restore.environment", [
      "old": profileLabel(choice.entry.binding?.environment ?? "")])
    case nil: return L("restore.same")
    }
  }

  private static func address(_ p: Object) -> String {
    if p.str("id") == "demo" { return p.str("name") }
    let access = L(p.flag("readonly") ? "ui.read_only" : "ui.read_write")
    if p.lite { return p.str("sqlite") + " · " + access }
    let host = p.str("user") + "@" + p.str("host") + ":" + String(p.num("port"))
    let ssh = p.str("ssh").isEmpty ? "" : "SSH " + p.str("ssh")
    return [host, p.str("database"), ssh, access].filter { !$0.isEmpty }.joined(separator: " · ")
  }

  @objc func change(_ sender: NSPopUpButton) {
    selection[sender.tag] = sender.selectedItem?.tag ?? -1
    update(sender.tag)
  }

  private func update(_ i: Int) {
    let options = plan.choices[i].candidates
    let detail = details[i]
    if options.indices.contains(selection[i]) {
      detail.stringValue = Self.address(options[selection[i]])
    } else {
      detail.stringValue = L(options.isEmpty ? "restore.noMatch" : "restore.chooseHint")
    }
    detail.toolTip = detail.stringValue
    dialog.apply.isEnabled = !selection.contains(-1)
  }

  func run() -> [Int]? { dialog.run() ? selection : nil }
}
