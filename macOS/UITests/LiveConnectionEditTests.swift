#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// A draft in another window is not a dependency of saving a favorite.
    func checkHomeConnectionUse(_ home: MainWindow, _ manager: Connections, _ folder: String) {
      guard let form = manager.editor, var profile = form.original else { exit(153) }
      precondition(home.workspaces.isEmpty && !form.attached)
      profile["mode"] = "Manual"
      let other = MainWindow()
      other.window?.alphaValue = 0
      other.window?.ignoresMouseEvents = true
      windows.append(other)
      let ws = Workspace(profile, owner: other, restore: true)
      ws.catalogSender = { _, _ in preconditionFailure("Unexpected directory request") }
      other.workspaces.append(ws)
      ws.newTab(sql: "SELECT 123", title: "Orders.sql", draft: true)
      let draft = ws.current!
      ws.newTab()
      other.activate(ws)
      form.database.stringValue = "reporting"
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.database))
      precondition(form.attached && form.connectButton.title == L("ui.connect"))
      precondition(form.status.stringValue == L("profiles.futureOnly") && form.saveOnly.isEnabled)
      precondition(form.connectionActions().items.first?.title == L("ui.save_connect"))
      precondition(form.status.frame.height == ceil(form.status.intrinsicContentSize.height))
      snapshot(manager.root, "connection-draft", folder)
      precondition(draft.lease.isEmpty && draft.job.isEmpty && draft.changed)
      precondition(manager.editor === form && form.database.stringValue == "reporting")
      draft.changed = false
      form.refreshUsage()
      precondition(form.saveOnly.isEnabled && form.status.stringValue == L("profiles.futureOnly"))
      snapshot(form.root, "connection-occupied", folder)
      var automatic = profile
      automatic["mode"] = "Auto"
      automatic["viewRevision"] = 1
      precondition(ws.applyPresentation(automatic) && ws.loadMode == "Auto" && !ws.catalogBusy)
      form.database.stringValue = "reporting"
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.database))
      other.window?.close()
      form.refreshUsage()
      precondition(!form.attached && form.saveOnly.isEnabled && form.connectButton.title == L("ui.connect"))
      precondition(manager.editor === form && form.database.stringValue == "reporting")
      form.database.stringValue = profile.str("database")
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.database))
      precondition(!form.dirty)
    }

    func checkQuickWorkspace(_ w: MainWindow, file: URL, folder: String, done: @escaping () -> Void) {
      guard let first = w.active, let tab = w.tab, let profile = w.active?.profile else { exit(158) }
      let released = { [weak lifetime = first.connectionOwner] in lifetime == nil }
      precondition(!released() && profile.isQuick && profile.flag("readonly"))
      precondition(!profile.flag("remember") && !profile.flag("mcp") && profile["password"] == nil)
      precondition(first.connectionButton?.title.hasPrefix(L("quick.badge")) == true)
      precondition(!w.hasSavedProfiles && !w.profiles.contains { $0.isQuick })
      let menu = w.connectionMenu(first)
      precondition(menu.items.contains { $0.identifier?.rawValue == "quick.saveAs" })
      precondition(!menu.items.contains { $0.identifier?.rawValue == "profiles.edit" })
      tab.runSQL("SELECT 42 AS answer")
      waitForLayout("quick query") { !tab.running && tab.rows.count == 1 } then: {
        precondition(cellText(tab.rows[0][0]) == "42" && !tab.lease.isEmpty)
        let lease = tab.lease
        self.snapshot(w.root, "quick-workspace", folder)
        w.open(profile, binding: first.connectionOwner)
        guard let second = w.active else { exit(159) }
        precondition(second !== first && second.connectionOwner === first.connectionOwner && w.tab?.lease.isEmpty == true)
        self.waitForLayout("duplicate quick workspace") { !second.catalogBusy } then: {
          w.disconnect()
          precondition(w.active === first && !released() && tab.lease == lease)
          w.saveQuickConnection(first)
          self.waitForLayout("save as connection") { w.chooser?.editor?.isCopy == true } then: {
            guard let editor = w.chooser?.editor else { exit(160) }
            precondition(editor.original == nil && editor.keep.state == .off && editor.password.stringValue.isEmpty)
            precondition(editor.path == profile.str("sqlite") && editor.ro.state == .on)
            precondition(URL(fileURLWithPath: editor.path).resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
            w.chooser?.finish(nil)
            self.waitForLayout("return to Quick Connect") { w.window?.attachedSheet == nil } then: {
              let list = try! RPC.call(["op": "list"]) as! [Object]
              precondition(list.count == 1 && !w.hasSavedProfiles && w.active === first && tab.lease == lease)
              w.disconnect()
              self.waitForLayout("last quick workspace closed") {
                self.pendingCloses == 0 && w.active == nil && released()
              } then: {
                precondition((try? RPC.call(["op": "query", "id": profile.str("id"), "revision": 0,
                  "sql": "SELECT 1"])) == nil)
                print("QA: Quick Connect, private query, duplicate, save-as preview and final release OK")
                done()
              }
            }
          }
        }
      }
    }

    /// The one-shot MySQL fixture rejects every test. Save must leave that first request
    /// for the explicit Test button and never install a workspace.
    func checkSaveOnly(_ owner: MainWindow, port: String, done: @escaping () -> Void) {
      let manager = Connections([], owner: owner)
      let workspaces = owner.workspaces.map(ObjectIdentifier.init)
      manager.newMySQL()
      guard let form = manager.editor else { exit(155) }
      form.name.stringValue = "Offline test"
      form.user.stringValue = "local_test"
      form.port.stringValue = port
      precondition(form.host.stringValue == "127.0.0.1" && form.remember.state == .off)
      form.saveOnly.performClick(nil)
      precondition(!form.testing && form.saving && !form.pendingSave)
      waitForLayout("save offline") { !manager.busy } then: {
        guard let locked = manager.editor, let saved = locked.original,
          saved.flag("locked"), !saved.flag("mcp"), UUID(uuidString: saved.str("id")) != nil
        else { exit(156) }
        precondition(owner.workspaces.map(ObjectIdentifier.init) == workspaces)
        locked.database.stringValue = "orders"
        locked.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: locked.database))
        locked.storeOnly()
        precondition(!locked.saving && !locked.testing && locked.status.stringValue == L("profiles.needPassword"))
        locked.database.stringValue = ""
        locked.password.stringValue = "fixture-only"
        locked.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: locked.password))
        precondition(!locked.profileChanged && locked.dirty && !locked.needsSave)
        precondition(locked.saveOnly.isEnabled && locked.connectButton.title == L("ui.connect"))
        locked.saveOnly.performClick(nil)
        precondition(locked.saving && !locked.testing && !locked.pendingSave)
        self.waitForLayout("update offline") { !manager.busy } then: {
          guard let updated = manager.editor, let profile = updated.original else { exit(157) }
          let id = saved.str("id")
          precondition(profile.str("id") == id && profile.num("revision") == 1 && !profile.flag("locked"))
          precondition(profile.str("database").isEmpty && updated.keep.state == .on)
          precondition(!updated.dirty && !updated.saveOnly.isHidden && !updated.saveOnly.isEnabled)
          precondition(updated.connectButton.title == L("ui.connect") && owner.workspaces.map(ObjectIdentifier.init) == workspaces)
          updated.database.stringValue = "orders"
          updated.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: updated.database))
          updated.storeOnly()
          precondition(updated.saving && !updated.testing && !updated.pendingSave)
          self.waitForLayout("save with existing credential") { !manager.busy } then: {
            let list = try! RPC.call(["op": "list"]) as! [Object]
            precondition(list.contains { $0.str("id") == id && $0.str("database") == "orders"
              && $0.num("revision") == 2 && !$0.flag("locked") && !$0.flag("mcp") })
            precondition(owner.workspaces.map(ObjectIdentifier.init) == workspaces)
            _ = try! RPC.call(["op": "remove", "id": id, "revision": 2])
            print("QA: offline create, password-only update and reuse without connecting OK")
            done()
          }
        }
      }
    }

    /// tests/app_lifecycle.py creates only the temporary databases used here.
    func checkLiveConnection(_ w: MainWindow, complete: @escaping () -> Void) {
      guard let home = ProcessInfo.processInfo.environment["SQLPIER_HOME"],
        home.hasPrefix("/tmp/pier-gui-"), let sample = w.active else { exit(143) }
      func wait(_ label: String, _ ready: @escaping () -> Bool, _ attempt: Int = 0,
        then action: @escaping () -> Void
      ) {
        if ready() { action(); return }
        if attempt > 110 {
          print("Connection check timed out", label, w.chooser?.editor?.status.stringValue ?? "")
          fflush(stdout)
          exit(144)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
          wait(label, ready, attempt + 1, then: action)
        }
      }
      func respond(_ yes: Bool, action: String) {
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let alert = NSApp.modalWindow?.delegate as? CompactAlert,
            alert.primary.title == L(action) else { exit(145) }
          if yes { alert.accept() } else { alert.back() }
        }
      }
      RPC.send(["op": "list"]) { result in
        guard let profiles = try? result.get() as? [Object],
          let p = profiles.first(where: { $0.str("name") == "Review" && $0.lite && $0.str("id") != "demo" }),
          p.flag("mcp") && !p.flag("readonly") else { exit(146) }
        w.profiles = profiles
        let other = MainWindow()
        other.window?.alphaValue = 0
        other.window?.ignoresMouseEvents = true
        self.windows.append(other)
        for window in [w, other] { window.open(p) }
        wait("bindings", { [w, other].allSatisfy { $0.active?.profile.str("id") == p.str("id") } }) {
          precondition(w.active?.profile.executionID != other.active?.profile.executionID)
          precondition(previewFolder != nil)
          QueryArchive.shared.setEnabled(true)
          w.tab?.runSQL("SELECT 5", origin: .editor)
          other.tab?.runSQL("SELECT 6")
          checkSessions()
        }
        func checkSessions() {
          wait("sessions", {
            [w, other].allSatisfy { $0.tab?.running == false && $0.tab?.rows.isEmpty == false }
          }) {
            guard let first = w.active, let second = other.active,
              let query = first.current, let mirror = second.current else { exit(147) }
            let lease = query.lease, otherLease = mirror.lease
            precondition(!lease.isEmpty && !otherLease.isEmpty && lease != otherLease)
            let archive = QueryArchive.shared
            precondition(query.timeline.entries.first?.connection == p.str("id"))
            precondition(archive.contains(connection: p.str("id"), revision: 0))
            precondition(!archive.contains(connection: query.profile.executionID, revision: 0))
            let merged = mirror.timeline.merged(with: archive.records, connection: mirror.profile.str("id"), revision: 0)
            precondition(merged.contains { $0.sql == "SELECT 5" && $0.state == .success })
            archive.setEnabled(false)
            archive.clear()
            // Inactive mode and the active lease are both sampled from the
            // temporary SQLite database. Neither action may reach the other tab.
            precondition(query.closeRisk.status == .automatic)
            let strip = w.transactionStrip
            func checkStrip(_ title: String) {
              precondition(!strip.isHidden && !strip.frame.intersects(w.times.frame))
              let caption = strip.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == title }!
              precondition(caption.frame.width >= caption.cell!.cellSize.width && strip.bounds.contains(caption.frame))
            }
            checkStrip(L("transaction.automatic"))
            let buttons = strip.subviews.compactMap { $0 as? Button }
            precondition(buttons.count == 2 && buttons.allSatisfy { $0.isHidden })
            func exercise(_ title: String, done: @escaping () -> Void) {
              w.transaction("BEGIN")
              wait("begin", { !query.running && query.closeRisk.status == .active }) {
                precondition(mirror.closeRisk.status == .automatic && !mirror.running)
                precondition(buttons.allSatisfy { !$0.isHidden && $0.isEnabled })
                checkStrip(L("transaction.active"))
                guard let action = buttons.first(where: { $0.title == title }) else { exit(152) }
                action.performClick(nil)
                wait("end", { !query.running && query.closeRisk.status == .automatic }) {
                  precondition(!query.closeRisk.mayRollback && buttons.allSatisfy { $0.isHidden })
                  precondition(query.lease == lease && mirror.lease == otherLease)
                  done()
                }
              }
            }
            exercise(L("transaction.commit")) {
              exercise(L("transaction.rollback")) { edit() }
            }
            func edit() {
              second.newTab(sql: "", draft: true)
              second.newTab(sql: "SELECT 19", draft: true)
              let saved = MainWindow.SavedWorkspace(second)
              precondition(saved.binding == WorkspaceBinding(p))
              var replacement = p
              replacement["id"] = "not-the-saved-connection"
              let plan = WorkspaceRestore([saved], profiles: [replacement])
              let review = WorkspaceReview(plan)
              precondition(!review.dialog.apply.isEnabled && review.selection == [-1])
              guard let picker = review.dialog.panel.initialFirstResponder as? NSPopUpButton
              else { exit(153) }
              picker.selectItem(withTag: 0)
              review.change(picker)
              precondition(review.dialog.apply.isEnabled && review.selection == [0])
              let restored = Workspace(p, owner: other, restore: true)
              let draft = restored.restorePage(saved.tabs.last!, trusted: false).tab
              precondition(draft.editor.string == "SELECT 19" && draft.changed)
              precondition(draft.lease.isEmpty && draft.job.isEmpty && !draft.running)
              w.chooseConnection(p.str("id"))
              wait("editor", { w.chooser?.editor?.original?.str("id") == p.str("id") }) {
                guard let manager = w.chooser, let editor = manager.editor else { exit(148) }
                var different = p
                different["sqlite"] = home + "/other.sqlite"
                do {
                  _ = try WorkspaceReconnect(second, target: different)
                  exit(149)
                } catch { precondition(error.localizedDescription == L("profiles.saveSQL")) }
                let before = editor.editRevision
                editor.env.selectItem(at: environmentNames.firstIndex(of: "Testing")!)
                editor.environmentChanged()
                precondition(editor.editRevision != before)
                precondition(editor.presentationOnly && editor.saveOnly.isEnabled)
                editor.storeOnly()
                wait("live update", { !editor.saving && manager.editor?.original?.num("viewRevision") == 1 }) {
                  guard let active = manager.editor else { exit(150) }
                  precondition(active.original?.flag("mcp") == true)
                  precondition(first.tabs.allSatisfy { $0.profile.str("environment") == "Testing" })
                  precondition(second.tabs.allSatisfy { $0.profile.str("environment") == "Testing" })
                  precondition(query.lease == lease && mirror.lease == otherLease)
                  for window in [w, other] {
                    let line = window.status.attributedStringValue
                    let name = (line.string as NSString).range(of: L("profile.testing"))
                    precondition(name.location != NSNotFound && window.active?.info.stringValue == "")
                    precondition(line.attribute(.foregroundColor, at: name.location, effectiveRange: nil) as? NSColor
                      == Design.environmentColor("Testing"))
                  }
                  active.env.selectItem(at: environmentNames.firstIndex(of: "Production")!)
                  active.environmentChanged()
                  precondition(!active.presentationOnly && active.ro.state == .on && active.ro.isEnabled)
                  active.ro.performClick(nil)
                  precondition(active.presentationOnly && !active.values().flag("readonly"))
                  active.ro.performClick(nil)
                  precondition(!active.presentationOnly && active.values().flag("readonly"))
                  precondition(!active.saveOnly.isHidden && active.saveOnly.isEnabled)
                  precondition(active.connectButton.title == L("ui.connect") && active.connectionActions().items.first?.title == L("ui.save_connect"))
                  respond(false, action: "ui.save_connect")
                  active.saveAndConnect()
                  wait("cancel", { !active.testing && !active.saving }) {
                    precondition(query.lease == lease && mirror.lease == otherLease)
                    precondition(w.active === first && other.active === second && active.dirty)
                    manager.finish(nil)
                    wait("close chooser", { w.window?.attachedSheet == nil }) { connectFromHome() }
                  }
                }
              }
            }
            func connectFromHome() {
              let homeWindow = MainWindow()
              homeWindow.window?.alphaValue = 0
              homeWindow.window?.ignoresMouseEvents = true
              self.windows.append(homeWindow)
              wait("home sample", {
                !homeWindow.loadingStart && homeWindow.tab?.running == false && homeWindow.active?.catalogBusy == false
              }) {
                homeWindow.disconnectAll()
                wait("home", { homeWindow.workspaces.isEmpty && homeWindow.embedded != nil }) {
                  homeWindow.embedded?.refresh(p.str("id"))
                  guard let edit = homeWindow.embedded?.editor, edit.original?.str("id") == p.str("id")
                  else { exit(154) }
                  // An edited Quick Connect must not rebind either saved workspace.
                  let file = URL(fileURLWithPath: home).appendingPathComponent("quick-" + UUID().uuidString + ".sqlite")
                  try! Data().write(to: file, options: .withoutOverwriting)
                  edit.path = file.path
                  edit.optionChanged(edit.ro)
                  edit.connectButton.performClick(nil)
                  precondition(edit.testing && !edit.pendingSave && !edit.saving)
                  wait("edited Quick Connect", { homeWindow.active?.profile.isQuick == true }) {
                    guard let quick = homeWindow.active else { exit(161) }
                    precondition(quick.profile.str("id") != p.str("id") && !quick.profile.flag("mcp"))
                    precondition(query.lease == lease && mirror.lease == otherLease && other.tab?.changed == true)
                    precondition(w.active === first && other.active === second)
                    let list = try! RPC.call(["op": "list"]) as! [Object]
                    precondition(!list.contains { $0.isQuick })
                    precondition(list.contains { $0.str("id") == p.str("id") && $0.flag("mcp") && $0.num("revision") == 0 })
                    homeWindow.disconnect()
                    wait("quick closed", { homeWindow.workspaces.isEmpty && homeWindow.embedded != nil }) {
                      homeWindow.embedded?.refresh(p.str("id"))
                      guard let form = homeWindow.embedded?.editor else { exit(162) }
                      w.transaction("BEGIN")
                      wait("transaction during save", { !query.running && query.closeRisk.status == .active }) {
                        saveFromHome(homeWindow, form, file.path)
                      }
                    }
                  }
                }
              }
            }
            func saveFromHome(_ homeWindow: MainWindow, _ edit: ConnectionEditor, _ path: String) {
              edit.path = path
              edit.env.selectItem(at: environmentNames.firstIndex(of: "Production")!)
              edit.environmentChanged()
              precondition(edit.attached && edit.saveOnly.isEnabled && edit.status.stringValue == L("profiles.futureOnly"))
              respond(true, action: "ui.save")
              edit.storeOnly()
              precondition(edit.saving && !edit.testing && !edit.pendingSave)
              wait("save without connecting", { !edit.saving && homeWindow.embedded?.editor?.original?.num("revision") == 1 }) {
                guard let next = homeWindow.embedded?.editor, let target = next.original else { exit(163) }
                precondition(homeWindow.workspaces.isEmpty && !target.flag("mcp") && target.flag("readonly"))
                precondition(first.configurationUpdated && second.configurationUpdated)
                precondition(first.connectionButton?.title.contains(L("profiles.updated")) == true)
                precondition(first.profile.num("revision") == 0 && !first.profile.flag("readonly"))
                precondition(query.closeRisk.status == .active && query.lease == lease && mirror.lease == otherLease)
                precondition(other.tab?.editor.string == "SELECT 19" && other.tab?.changed == true)
                do { _ = try WorkspaceReconnect(first, target: target); exit(164) }
                catch { precondition(error.localizedDescription == L("profiles.transaction")) }
                // A previously unexecuted tab in the old workspace must still reach the old file.
                second.newTab()
                let late = second.current!
                late.runSQL("SELECT name FROM marker")
                wait("late tab", { !late.running && late.rows.count == 1 }) {
                  precondition(cellText(late.rows[0][0]) == "old" && !late.lease.isEmpty)
                  other.open(second.profile, binding: second.connectionOwner)
                  guard let copy = other.active, copy !== second else { exit(165) }
                  precondition(copy.configurationUpdated && copy.profile.executionID == second.profile.executionID)
                  precondition(copy.current?.lease.isEmpty == true)
                  other.disconnect()
                  // Closing the selected copy can focus the built-in sample instead.
                  precondition(!other.workspaces.contains { $0 === copy } && copy.connectionOwner == nil)
                  precondition(other.workspaces.contains { $0 === second } && mirror.lease == otherLease)
                  other.activate(second)
                  guard let current = homeWindow.embedded?.editor, current.original?.num("revision") == 1
                  else { exit(166) }
                  current.name.stringValue += " v2"
                  current.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: current.name))
                  current.saveAndConnect()
                  verifyNewWindow(homeWindow)
                }
              }
            }
            func verifyNewWindow(_ homeWindow: MainWindow) {
              wait("open in initiating window", { homeWindow.active?.profile.str("id") == p.str("id") }) {
                guard let ws = homeWindow.active else { exit(151) }
                precondition(homeWindow.workspaces.count == 1 && homeWindow.embedded == nil)
                precondition(ws.profile.str("environment") == "Production" && ws.profile.flag("readonly"))
                precondition(ws.profile.num("revision") == 1 && !ws.profile.flag("mcp") && !ws.configurationUpdated)
                ws.layoutPanels()
                precondition(!ws.info.isHidden && ws.info.stringValue == L("profile.production"))
                precondition(ws.info.textColor == Design.environmentColor("Production"))
                precondition(ws.tabs.allSatisfy { $0.lease.isEmpty && $0.job.isEmpty && $0.rows.isEmpty })
                precondition(w.active === first && other.active === second && query.lease == lease && mirror.lease == otherLease)
                precondition(query.closeRisk.status == .active && second.tabs.contains { $0.changed && $0.editor.string == "SELECT 19" })
                w.transaction("ROLLBACK")
                wait("original rollback", { !query.running && query.closeRisk.status == .automatic }) {
                  precondition(query.lease == lease)
                  respond(true, action: "start.reconnect")
                  w.reconnectWorkspace(first)
                  wait("selected reconnect", { w.active !== first && w.active?.profile.num("revision") == 1 }) {
                    precondition(w.active?.configurationUpdated == false && w.tab?.job.isEmpty == true)
                    precondition(w.tab?.editor.string == "" && w.tab?.lease.isEmpty == true)
                    precondition(first.connectionOwner == nil && homeWindow.active === ws)
                    precondition(other.active === second && mirror.lease == otherLease && second.configurationUpdated)
                    precondition(second.tabs.contains { $0.changed && $0.editor.string.isEmpty })
                    second.tabs.forEach { $0.changed = false }
                    other.window?.close()
                    homeWindow.window?.close()
                    w.activate(sample)
                    complete()
                  }
                }
              }
            }
          }
        }
      }
    }
  }
#endif
