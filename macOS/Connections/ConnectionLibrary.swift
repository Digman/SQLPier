import AppKit
import Darwin

extension FavoriteFolders {
  var wire: Object {
    ["folders": folders.map { ["id": $0.id, "name": $0.name] }, "parents": parents]
  }
  static func decode(_ object: Object, collapsed: Set<String>) throws -> Self {
    guard let raw = object["folders"] as? [Object],
      let parents = object["parents"] as? [String: String]
    else { throw PierError(L("transfer.invalid")) }
    let folders = raw.map { Folder(id: $0.str("id"), name: $0.str("name")) }
    let ids = Set(folders.map(\.id))
    guard !ids.contains(""), ids.count == folders.count else {
      throw PierError(L("transfer.invalid"))
    }
    return Self(folders: folders, parents: parents, collapsed: collapsed.intersection(ids))
  }
}

/// The service owns the library. A write to a stable, content-free file invalidates
/// window snapshots after imports, external edits, validation errors and recovery.
final class ConnectionLibrary {
  private weak var owner: MainWindow?
  private var source: DispatchSourceFileSystemObject?
  private var pending: DispatchWorkItem?
  private var path = ""
  private var reading = false
  private var requests = [(Result<Void, Error>) -> Void]()
  private(set) var document = ""
  private(set) var issue = ""
  private(set) var generation = ""
  var folders = FavoriteFolders()
  var collapsed: Set<String> {
    get {
      guard previewFolder == nil else { return [] }
      return Set(Preferences.storage.stringArray(forKey: "connectionCollapsedIDs") ?? [])
    }
    set {
      folders.collapsed = newValue
      if previewFolder == nil {
        Preferences.storage.set(Array(newValue).sorted(), forKey: "connectionCollapsedIDs")
      }
    }
  }

  init(_ owner: MainWindow) { self.owner = owner }
  deinit {
    source?.cancel()
    pending?.cancel()
  }

  func load(_ after: @escaping (Result<Void, Error>) -> Void) {
    requests.append(after)
    read()
  }

  private func read() {
    guard !reading, !requests.isEmpty else { return }
    reading = true
    let callbacks = requests
    requests.removeAll()
    RPC.send(["op": "connectionLibrary"]) { [weak self] reply in
      guard let self else { return }
      let applied = Result { try self.receive(reply.get()) }
      callbacks.forEach { $0(applied) }
      self.reading = false
      self.read()
    }
  }

  private func receive(_ value: Any) throws {
    guard let owner else { return }
    guard let data = value as? Object, let items = data["profiles"] as? [Object],
      let layout = data["layout"] as? Object, !data.str("generation").isEmpty
    else { throw PierError(L("transfer.invalid")) }
    let changed = !generation.isEmpty && generation != data.str("generation")
    folders = try FavoriteFolders.decode(layout, collapsed: collapsed)
    document = data.str("path")
    generation = data.str("generation")
    issue = data.str("issue")
    if issue.isEmpty && data.flag("credentialCleanupRequired") { issue = L("profiles.cleanup") }
    owner.profiles = items.map { p in
      var q = p
      if p.str("id") == "demo" { q["name"] = "SQLPier · " + L("profile.demo") }
      return q
    }
    #if SQLPIER_UI_TESTS
      if previewFolder != nil
        && ProcessInfo.processInfo.environment["SQLPIER_WINDOW_FIXTURE"] != "library"
      {
        return
      }
    #endif
    observe(data.str("signal"))
    // Any reader can be first to see an edit, including a save in this window.
    // Publish after the read's completion handlers have updated selection.
    if changed {
      let version = generation
      let manager = owner.connectionManager
      manager?.refreshPending = true
      DispatchQueue.main.async { [weak self, weak owner, weak manager] in
        guard let owner, self?.generation == version else { return }
        if let manager, owner.connectionManager === manager, !manager.refreshPending { return }
        owner.updateConnectionViews()
      }
    }
  }

  private func observe(_ file: String) {
    guard !file.isEmpty, file != path else { return }
    let fd = open(file, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return }
    source?.cancel()
    path = file
    let watcher = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
    watcher.setCancelHandler { close(fd) }
    watcher.setEventHandler { [weak self] in
      guard let self else { return }
      if self.source?.data.intersection([.delete, .rename]).isEmpty == false {
        self.path = ""
        self.source?.cancel()
      }
      self.invalidate()
    }
    watcher.resume()
    source = watcher
    // Close the small gap between requesting the initial snapshot and subscribing.
    if let handle = FileHandle(forReadingAtPath: file) {
      defer { try? handle.close() }
      if (try? handle.read(upToCount: 37)) != Data(generation.utf8) { invalidate() }
    }
  }

  private func invalidate() {
    pending?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, let owner = self.owner, owner.window != nil else { return }
      self.load { _ in }
    }
    pending = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
  }

  func reveal() {
    guard !document.isEmpty else { return }
    let url = URL(fileURLWithPath: document)
    NSWorkspace.shared.activateFileViewerSelecting(
      [FileManager.default.fileExists(atPath: document) ? url : url.deletingLastPathComponent()])
  }
}

extension MainWindow {
  func updateConnectionViews(select: String? = nil) {
    for profile in profiles
    where workspaces.contains(where: { $0.profile.str("id") == profile.str("id") }) {
      favoriteUpdated(profile)
      applyPresentation(profile)
    }
    guard let manager = connectionManager else {
      if workspaces.isEmpty, !loadingStart, startPage != nil, window?.attachedSheet == nil,
        hasSavedProfiles || !directory.issue.isEmpty || !directory.folders.folders.isEmpty
      {
        displayConnections(select)
      }
      return
    }
    manager.showFileIssue()
    guard !reopening, !manager.busy, manager.editor?.testing != true, manager.hostWindow.attachedSheet == nil,
      manager.editor?.dirty != true,
      select != nil || manager.editor == nil || manager.editor?.original != nil
    else {
      manager.refreshPending = true
      return
    }
    manager.refreshPending = false
    let id = select ?? manager.currentNode?.id
    manager.library = directory.folders
    manager.profiles = profiles
    if select != nil { manager.search.stringValue = "" }
    manager.refresh(id)
  }
}

extension Connections {
  func showFileIssue() {
    let reason = owner?.directory.issue ?? ""
    warning.isHidden = reason.isEmpty
    warning.toolTip = reason.isEmpty ? nil : displayError(reason)
    warning.setAccessibilityLabel(L("transfer.fileIssue"))
  }
  func explainFileIssue() {
    guard let owner else { return }
    let reason = displayError(owner.directory.issue)
    if alert(
      L("transfer.fileIssue"), reason + "\n" + L("transfer.recovery"), confirm: L("transfer.reveal")
    ) {
      owner.directory.reveal()
    }
  }
  func applyPendingRefresh() {
    guard refreshPending, let owner, owner.connectionManager === self else { return }
    owner.updateConnectionViews()
  }

  // A sheet or an outline selection can be mid-transition when AppKit calls
  // our delegate. Rebuild outside that callback and only if a refresh is due.
  func replayWhenReady() {
    guard refreshPending else { return }
    DispatchQueue.main.async { [weak self] in self?.applyPendingRefresh() }
  }

  @objc func connectionSheetEnded(_ notification: Notification) {
    guard notification.object as? NSWindow === hostWindow else { return }
    replayWhenReady()
  }
}
