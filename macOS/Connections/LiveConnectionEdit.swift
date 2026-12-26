import AppKit

/// Only an explicit reconnect replaces a workspace. Saving a favorite never
/// enters this path. Recheck the selected pages after the alert and network I/O.
struct WorkspaceReconnect {
  let workspace: Workspace
  let target: Object
  let keepQueries: Bool
  private let snapshot: WindowCloseTarget
  private let sessions: [DesktopSession]
  private let originalVersion: Int
  private let executionID: String

  init(_ ws: Workspace, target: Object) throws {
    guard let owner = ws.owner, owner.workspaces.contains(where: { $0 === ws }),
      let app = NSApp.delegate as? App, !app.terminating, app.windows.contains(where: { $0 === owner }),
      ws.profile.str("id") == target.str("id"), !ws.profile.isQuick, ws.profile.str("id") != "demo"
    else { throw PierError(L("profiles.stateChanged")) }
    guard !owner.transferring, owner.window?.attachedSheet == nil, !ws.catalogBusy, ws.tableWrite == nil,
      !ws.workPages.contains(where: { $0.panel != nil }),
      !owner.toolsOpen.contains(where: { $0.source?.workspace === ws || $0.source == nil })
    else { throw PierError(L("profiles.finishWork")) }
    let same = WorkspaceBinding(ws.profile).target == WorkspaceBinding(target).target
      && ws.tabs.allSatisfy { DatabaseScope.accepts($0.dbName, for: target) }
    for tab in ws.tabs {
      guard !tab.running, !tab.pendingStart, !tab.savingOutput, !tab.gridEditing.pending,
        !tab.missingReceipt, !tab.statusUnknown, tab.gridEditing.borrowed == nil,
        !tab.reconnecting, !tab.pageLoading, tab.rowCheck == nil, !tab.closedSession,
        !tab.previewLoading, tab.sampleReads.isEmpty, !tab.fetchingFields
      else { throw PierError(L("profiles.finishWork")) }
      guard !tab.closeRisk.mayRollback else { throw PierError(L("profiles.transaction")) }
      guard same || !tab.changed else { throw PierError(L("profiles.saveSQL")) }
    }
    workspace = ws
    self.target = target
    keepQueries = same
    snapshot = WindowCloseTarget(owner, only: ws)
    sessions = ws.tabs.compactMap(DesktopSession.init)
    originalVersion = ws.profile.num("viewRevision")
    executionID = ws.profile.executionID
  }

  func validate() throws {
    let current = try WorkspaceReconnect(workspace, target: target)
    guard snapshot == current.snapshot, keepQueries == current.keepQueries, sessions == current.sessions,
      originalVersion == current.originalVersion else { throw PierError(L("profiles.stateChanged")) }
  }

  func confirm() -> Bool {
    func address(_ p: Object) -> String {
      let endpoint: String
      if p.lite { endpoint = p.str("sqlite") }
      else {
        let db = p.str("database")
        let transport = p.flag("tls") ? " · TLS" : (p.str("ssh").isEmpty ? "" : " · SSH " + p.str("ssh"))
        endpoint = p.str("user") + "@" + p.str("host") + ":" + String(p.num("port"))
          + (db.isEmpty ? "" : " / " + db) + transport
      }
      return endpoint + " · " + profileLabel(p.str("environment"))
        + " · " + L(p.flag("readonly") ? "ui.read_only" : "ui.read_write")
    }
    let old = workspace.profile
    let start = address(old), end = address(target)
    let route = start == end ? end : start + "\n→ " + end
    let effect = L("profiles.reconnectScope") + " " + L(keepQueries ? "profiles.keepSQL" : "profiles.newTarget")
    return CompactAlert(L("profiles.reconnectTitle", ["name": old.str("name")]),
      route + "\n\n" + effect, confirm: L("start.reconnect")).run()
  }

  /// A read-only service check: no workspace is retired on a failed or lost reply.
  func check(_ connection: WorkspaceConnection) throws {
    let request: Object = ["op": "checkReconnect", "id": executionID,
      "target": connection.profile.executionID, "tabs": sessions.map(\.identity)]
    guard try RPC.call(request) as? Bool == true else { throw PierError(L("profiles.sessionsChanged")) }
  }

  func install(_ connection: WorkspaceConnection) throws {
    try validate()
    let old = workspace
    guard let owner = old.owner, let index = owner.workspaces.firstIndex(where: { $0 === old }),
      let latest = owner.profiles.first(where: { $0.str("id") == target.str("id") }),
      latest.num("revision") == target.num("revision"), latest.num("viewRevision") == target.num("viewRevision")
    else { throw PierError(L("profiles.changed")) }
    let next = Workspace(connection.profile, owner: owner, restore: true)
    next.connectionOwner = connection
    next.frame = old.frame
    next.side.isHidden = old.side.isHidden
    next.split.setPosition(old.side.frame.width, ofDividerAt: 0)
    owner.workspaces[index] = next
    if owner.active === old { owner.active = next }
    if owner.peer === old { owner.peer = next }
    let active = owner.active, peer = owner.peer
    if let position = owner.content.arrangedSubviews.firstIndex(where: { $0 === old }) {
      owner.content.removeArrangedSubview(old)
      old.removeFromSuperview()
      owner.content.insertArrangedSubview(next, at: position)
    }
    if keepQueries, !old.workPages.isEmpty {
      let pages = old.workPages.map { page -> WorkPage in
        let copy = next.restorePage(MainWindow.SavedTab(page), trusted: false)
        copy.tab.document = page.tab.document
        copy.tab.editor.options = page.tab.editor.options
        return copy
      }
      let selected = pages[old.pageIndex]
      next.database = selected.tab.dbName
      next.selectDatabaseItem(next.database)
      next.display(selected)
    } else {
      next.newTab()
    }
    old.stopBrowser()
    old.tabs.forEach { $0.close() }
    old.connectionOwner = nil
    owner.active = active
    owner.peer = peer
    next.startBrowser()
    owner.content.adjustSubviews()
    owner.tabs()
    owner.updateToolbar()
  }
}

extension MainWindow {
  func reconnectWorkspace(_ ws: Workspace) {
    guard !reopening, window?.attachedSheet == nil, ws.owner === self else { return }
    reopening = true
    reloadProfiles(onError: { [weak self] error in
      self?.reopening = false
      notice(L("ui.open_failed"), error.localizedDescription)
    }) { [weak self, weak ws] in
      guard let self else { return }
      self.reopening = false
      guard let ws, self.workspaces.contains(where: { $0 === ws }) else { return }
      do {
        guard let target = self.profiles.first(where: { $0.str("id") == ws.profile.str("id") })
        else { throw PierError(L("profiles.changed")) }
        let plan = try WorkspaceReconnect(ws, target: target)
        guard plan.confirm() else { return }
        try plan.validate()
        self.reopen(target, replacing: plan)
      } catch { notice(L("start.reconnect"), error.localizedDescription) }
    }
  }
}
