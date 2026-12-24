import AppKit

/// The selected profile stays immutable until a single save operation succeeds.
/// A copy has no reference to the source's credential or MCP authorization.
final class ConnectionEditor: NSObject, NSTextFieldDelegate {
  weak var manager: Connections?
  var path: String
  let original: Object?
  let isCopy: Bool
  let root = Panel(Design.canvas), group = Panel(Design.canvas)
  let name = field(), host = field("127.0.0.1"), port = field("3306"), user = field(),
    password = NSSecureTextField()
  let database = field("", L("catalog.placeholder")), ssh = field("", "user@host")
  let ca = CertificatePathField(frame: .zero)
  let caBrowse = NSButton(title: L("profiles.browse"), target: nil, action: nil)
  private let caHint = label("")
  var chooseCertificateFile = Connections.chooseFile
  let env = popup(environmentNames.map(profileLabel))
  var modeIndex = 0
  var modeButtons = [NSButton]()
  let tls = NSButton(checkboxWithTitle: L("connection.strict"), target: nil, action: nil)
  let remember = NSButton(
    checkboxWithTitle: L("ui.store_password_in_keychain"), target: nil, action: nil)
  let keep = NSButton(checkboxWithTitle: L("profiles.keep"), target: nil, action: nil)
  let ro = NSButton(checkboxWithTitle: L("ui.read_only"), target: nil, action: nil)
  let transportNote = label(L("ui.unencrypted_connection"), 11.5, .medium)
  private let transportIcon = NSImageView()
  let status = NSTextField(wrappingLabelWithString: ""), spinner = NSProgressIndicator()
  let test = NSButton(), cancel = NSButton(), save = Button("") {}, saveOnly = NSButton()
  private var retryConnection = false
  let file = label("")
  private(set) var page = 0
  private(set) var pageButtons = [Button]()
  var testing = false, saving = false, dismissed = false, pendingSave = false, uncertain = false
  var successful = false, previousReadOnly = false, production = false
  var before = NSDictionary()
  var mysql: Bool { path.isEmpty }
  var profileChanged: Bool {
    (mysql && DatabaseScope.parse(database.stringValue) == nil) || !before.isEqual(to: values())
      || keep.state != initialKeep
  }
  var dirty: Bool {
    isCopy || (original == nil && !mysql) || profileChanged
      || (!password.stringValue.isEmpty && keep.state != .on)
  }
  var needsSave: Bool {
    original == nil || profileChanged || (dirty && original?.flag("locked") != true)
  }
  var attached: Bool {
    guard let original, let app = NSApp.delegate as? App else { return false }
    return app.windows.contains { window in
      window.workspaces.contains { $0.profile.str("id") == original.str("id") }
    }
  }
  var presentationOnly: Bool {
    guard original != nil, keep.state == initialKeep, password.stringValue.isEmpty,
      !mysql || DatabaseScope.parse(database.stringValue) != nil
    else { return false }
    var actual = values()
    guard !before.isEqual(to: actual) else { return false }
    for key in ["name", "mode"] { actual[key] = before[key] }
    return before.isEqual(to: actual)
  }
  private var displayedAttached = false
  func refreshActions() {
    updateTransportNote()
    displayedAttached = attached
    let enabled = !testing && !saving && !uncertain
    let activeEdit = displayedAttached && needsSave
    let asCopy = activeEdit && !presentationOnly
    if retryConnection && !needsSave {
      save.title = L("connection.retry")
    } else if activeEdit {
      save.title = L(asCopy ? "profiles.saveDraft" : "profiles.apply")
    } else {
      save.title = L(needsSave ? "ui.save_connect" : "ui.connect")
    }
    save.isEnabled = enabled
    saveOnly.isEnabled = enabled && needsSave && !asCopy
    let inline = manager?.embedded == true
    saveOnly.isHidden = inline && (!needsSave || asCopy)
    cancel.isHidden = inline && !dirty && original != nil && !testing && !uncertain
    save.setAccessibilityLabel(save.title)
    let width = max(98, save.intrinsicContentSize.width + 14)
    let row = DialogActions(width: root.bounds.width, centerY: 29)
    let actions: [(NSButton, CGFloat)] = [(cancel, 100), (saveOnly, 92), (save, width)]
    row.trailing(actions.filter { !$0.0.isHidden })
    row.leading([(test, 118)])
  }
  private func changed() {
    if !dirty { manager?.replayWhenReady() }
    guard !testing && !saving && !uncertain else { return }
    if retryConnection || successful { status.stringValue = "" }
    retryConnection = false
    successful = false
    if presentationOnly {
      update(L("profiles.display"))
    } else if attached {
      update(L("profiles.inUse"))
    } else if original?.flag("mcp") == true {
      update(L("profiles.revoke"))
    } else {
      refreshActions()
    }
  }
  func controlTextDidChange(_ n: Notification) {
    if n.object as? NSTextField === ca { updateCertificateHelp() }
    changed()
  }
  @objc func optionChanged() { changed() }
  @objc private func transportChanged() {
    toggleTLS()
    changed()
  }
  var initialKeep: NSControl.StateValue = .off
  init(manager: Connections, path: String, source: Object?, duplicate: Bool) {
    self.manager = manager
    self.path = path
    original = duplicate ? nil : source
    isCopy = duplicate
    super.init()
    root.box(0, 0, 589, 536)
    password.bezelStyle = .roundedBezel
    name.stringValue =
      path.isEmpty ? L("profile.local_mysql") : URL(fileURLWithPath: path).lastPathComponent
    tls.state = .off
    ro.state = .off
    if let p = source {
      name.stringValue =
        duplicate
        ? FavoriteFolders.copyName(
          for: p.str("name"), existing: manager.profiles.map { $0.str("name") }) : p.str("name")
      if mysql {
        host.stringValue = p.str("host")
        port.stringValue = String(p.num("port"))
        user.stringValue = p.str("user")
        database.stringValue = DatabaseScope.input(DatabaseScope.names(p))
        ca.stringValue = p.str("ca")
        ssh.stringValue = p.str("ssh")
        tls.state = p.flag("tls") ? .on : .off
        remember.state = (!duplicate && p.flag("remember")) ? .on : .off
        initialKeep = (!duplicate && !p.flag("locked")) ? .on : .off
        keep.state = initialKeep
      }
      env.selectItem(at: environmentNames.firstIndex(of: p.str("environment")) ?? 0)
      modeIndex = loadingModes.firstIndex(of: p.str("mode")) ?? 0
      ro.state = p.flag("readonly") ? .on : .off
    }
    for input in [name, host, port, user, password, database, ssh, ca] { input.delegate = self }
    for b in [remember, ro] as [NSControl] {
      b.target = self
      b.action = #selector(optionChanged)
    }
    for b in [tls, keep] {
      b.target = self
      b.action = #selector(transportChanged)
    }
    caBrowse.target = self
    caBrowse.action = #selector(selectCertificate)
    caBrowse.setAccessibilityLabel(L("connection.chooseCA"))
    ca.onDrop = { [weak self] url in self?.applyCertificate(url) == true }
    let icon = NSImageView()
    icon.image = NSImage(
      systemSymbolName: mysql ? "cylinder" : "doc.text", accessibilityDescription: nil)
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.contentTintColor = mysql ? Design.accent : Design.positive
    icon.box(15, 484, 26, 26)
    let title = label(mysql ? "MySQL / MariaDB" : "SQLite", InterfaceType.pageTitle, .semibold)
    title.textColor = Design.text
    title.setFrameOrigin(NSPoint(x: 53, y: round(497 - title.frame.height / 2)))
    let caption = label("")
    caption.textColor = Design.muted
    if original == nil { caption.stringValue = L("profiles.add") }
    if !manager.pendingFolder.isEmpty {
      let path = manager.library.path(manager.pendingFolder)
      caption.stringValue = [caption.stringValue, path].filter { !$0.isEmpty }.joined(
        separator: "  ·  ")
    }
    caption.toolTip = caption.stringValue
    let captionX = title.frame.maxX + 12
    let captionEnd: CGFloat = manager.embedded && original != nil ? 448 : 577
    let captionHeight = caption.intrinsicContentSize.height
    caption.box(captionX, round(497 - captionHeight / 2), captionEnd - captionX, captionHeight)
    let rule = Panel(Design.rule)
    rule.box(12, 434, 565, 1)
    group.box(0, 122, 589, 310)
    for index in 0..<(mysql ? 3 : 2) {
      let button = Button("") { [weak self] in self?.select(index) }
      button.style = .section
      pageButtons.append(button)
      root.addSubview(button)
    }
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    status.isSelectable = true
    status.font = .systemFont(ofSize: 12)
    status.maximumNumberOfLines = 3
    status.lineBreakMode = .byTruncatingTail
    transportIcon.image = NSImage(systemSymbolName: "lock.open", accessibilityDescription: nil)
    transportIcon.contentTintColor = .systemOrange
    transportIcon.box(14, 66, 16, 16)
    transportNote.box(36, 64, 532, 20)
    transportNote.toolTip = transportNote.stringValue
    transportNote.textColor = .secondaryLabelColor
    for (button, key, action) in [
      (test, "ui.test", #selector(check)), (cancel, "ui.cancel", #selector(dismiss)),
      (saveOnly, "ui.save", #selector(storeOnly)),
      (save, original == nil ? "ui.save_connect" : "ui.connect", #selector(connect)),
    ] {
      button.title = L(key)
      button.bezelStyle = .rounded
      button.target = self
      button.action = action
    }
    save.style = .primary
    save.toolTip = nil
    cancel.keyEquivalent = "\u{1b}"
    save.keyEquivalent = "\r"
    let line = Panel(Design.rule)
    line.box(12, 59, 565, 1)
    root.add(
      icon, title, caption, rule, group, spinner, status, transportIcon, transportNote, line, test,
      cancel, saveOnly, save)
    env.target = self
    env.action = #selector(environmentChanged)
    environmentChanged()
    before = values() as NSDictionary
    select(0)
    if duplicate {
      update(L("profiles.noSecret"))
    } else if attached {
      update(L("profiles.inUse"))
    } else if original?.flag("mcp") == true {
      update(L("profiles.revoke"))
    } else if original?.flag("locked") == true {
      update(L("ui.unlock_this_profile_with_its_password"))
    }
  }
  private func layoutPages() {
    let modeTitles = loadingModes.map { L("start.mode", ["mode": profileLabel($0)]) }
    let titles = [L("profiles.info"), modeTitles[modeIndex], L("profiles.advanced")]
    let tabFont = NSFont.systemFont(ofSize: InterfaceType.noticeTitle, weight: .semibold)
    var x: CGFloat = 5
    for (i, button) in pageButtons.enumerated() {
      button.title = titles[i]
      button.setAccessibilityLabel(titles[i])
      button.selected = page == i
      button.setAccessibilityValue(button.selected ? 1 : 0)
      button.font = button.selected ? tabFont : .systemFont(ofSize: InterfaceType.noticeTitle)
      let candidates = i == 1 ? modeTitles : [titles[i]]
      let width =
        candidates.reduce(CGFloat.zero) {
          max($0, ceil(($1 as NSString).size(withAttributes: [.font: tabFont]).width))
        } + 18
      button.box(x, 434, width, 36)
      x += width + 16
    }
  }
  private func row(
    _ key: String, _ input: NSControl, _ y: CGFloat, _ width: CGFloat = 469,
    x: CGFloat = 108, labelWidth: CGFloat = 92
  ) {
    let label = label(L(key), 12.5, .regular)
    label.textColor = Design.glyph
    label.alignment = .right
    let height = label.intrinsicContentSize.height
    label.box(x - labelWidth - 15, y + round((30 - height) / 2), labelWidth, height)
    input.font = .systemFont(ofSize: InterfaceType.noticeTitle)
    input.controlSize = .large
    if let field = input as? NSTextField, field.isBezeled {
      // AppKit pins text to the top of a stretched field. Use equal whole-point
      // insets around the label, keeping the field at least its native height.
      let inset = ceil((field.intrinsicContentSize.height - height) / 2)
      field.box(x, label.frame.minY - inset, width, height + 2 * inset)
    } else {
      let inputHeight = input === file ? input.intrinsicContentSize.height : 30
      input.box(x, y + round((30 - inputHeight) / 2), width, inputHeight)
    }
    input.setAccessibilityLabel(label.stringValue)
    group.add(label, input)
  }
  private func fileRow(_ key: String, _ input: NSTextField, _ button: NSButton, _ y: CGFloat) {
    button.controlSize = .large
    button.font = InterfaceType.actionFont
    let width = max(94, ceil(button.intrinsicContentSize.width) + 12)
    row(key, input, y, 469 - width - 8)
    button.box(577 - width, y, width, 30)
    group.add(button)
  }
  private func checkbox(_ item: NSButton, _ y: CGFloat, x: CGFloat = 108, width: CGFloat = 469) {
    item.box(x, y, width, 23)
    item.font = .systemFont(ofSize: 12.5)
    group.add(item)
  }
  func select(_ index: Int) {
    guard pageButtons.indices.contains(index) else { return }
    for view in group.subviews { view.removeFromSuperview() }
    page = index
    layoutPages()
    modeButtons.removeAll()
    if index == 0 {
      let envWidth = max(
        63,
        ceil(
          (L("ui.environment") as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12.5)
          ]).width) + 8)
      let secondaryWidth: CGFloat = max(98, min(126, env.intrinsicContentSize.width + 6))
      let inputWidth = 469 - secondaryWidth - envWidth - 27
      row("start.name", name, 264, inputWidth)
      row("ui.environment", env, 264, secondaryWidth, x: 577 - secondaryWidth, labelWidth: envWidth)
      if mysql {
        row("ui.host", host, 219, inputWidth)
        row("ui.port", port, 219, secondaryWidth, x: 577 - secondaryWidth, labelWidth: envWidth)
        row("ui.user", user, 174)
        row("ui.password", password, 129)
        if initialKeep == .on {
          checkbox(keep, 101, width: 210)
          checkbox(remember, 101, x: 334, width: 243)
        } else {
          checkbox(remember, 101)
        }
        row("ui.default_db", database, 57)
        database.toolTip = L("catalog.placeholder")
        let help = label(L("catalog.syntax"))
        help.textColor = Design.muted
        help.box(108, 35, 469, help.intrinsicContentSize.height)
        group.add(help)
        tls.title = L("start.tls")
        tls.toolTip = L("connection.strict")
        tls.setAccessibilityHelp(L("connection.strict"))
        ro.title = L("ui.read_only_profile")
        checkbox(tls, 0, width: 125)
        checkbox(ro, 0, x: 240, width: 326)
      } else {
        file.stringValue = path
        file.lineBreakMode = .byTruncatingMiddle
        file.toolTip = path
        file.isSelectable = true
        let browse = NSButton(
          title: L("profiles.browse"), target: self, action: #selector(selectFile))
        fileRow("ui.file", file, browse, 219)
        checkbox(ro, 178)
      }
    } else if index == 1 {
      showModes()
    } else {
      showAdvanced()
    }
    toggleTLS()
    root.window?.recalculateKeyViewLoop()
  }
  @objc func chooseMode(_ sender: NSButton) {
    guard loadingModes.indices.contains(sender.tag) else { return }
    modeIndex = sender.tag
    layoutPages()
    for button in modeButtons { button.state = button.tag == modeIndex ? .on : .off }
    changed()
  }
  @discardableResult
  private func heading(_ key: String, top: CGFloat) -> CGFloat {
    let title = label(L(key), InterfaceType.panelTitle, .semibold)
    title.textColor = Design.text
    title.setFrameOrigin(NSPoint(x: 12, y: top - title.frame.height))
    group.add(title)
    return title.frame.minY
  }
  @discardableResult
  private func note(_ text: String, x: CGFloat, top: CGFloat) -> CGFloat {
    let detail = NSTextField(wrappingLabelWithString: text)
    detail.font = .systemFont(ofSize: InterfaceType.body)
    detail.textColor = Design.muted
    detail.preferredMaxLayoutWidth = 577 - x
    let height = ceil(detail.intrinsicContentSize.height)
    detail.box(x, top - height, detail.preferredMaxLayoutWidth, height)
    group.add(detail)
    return detail.frame.minY
  }
  private func divider(at y: CGFloat) {
    let line = Panel(Design.rule)
    line.box(12, y, 565, 1)
    group.add(line)
  }
  private func showModes() {
    var top = heading("catalog.choose", top: 292) - 16
    let automatic =
      mysql
      ? L("catalog.autoInfo", ["limit": String(CatalogPolicy.autoColumnLimit)])
      : L("catalog.sqliteAuto")
    let descriptions = [automatic, L("catalog.manualInfo")]
    for idx in loadingModes.indices {
      let radio = NSButton(
        radioButtonWithTitle: profileLabel(loadingModes[idx]), target: self,
        action: #selector(chooseMode(_:)))
      radio.tag = idx
      radio.font = .systemFont(ofSize: InterfaceType.noticeTitle, weight: .semibold)
      radio.state = modeIndex == idx ? .on : .off
      radio.box(14, top - 24, ceil(radio.intrinsicContentSize.width), 24)
      radio.setAccessibilityHelp(descriptions[idx])
      modeButtons.append(radio)
      group.add(radio)
      if idx == 0 {
        let badge = label(
          L(mysql ? "catalog.recommended" : "catalog.default"), InterfaceType.caption, .medium)
        badge.textColor = Design.accent
        badge.setFrameOrigin(
          NSPoint(x: radio.frame.maxX + 6, y: round(radio.frame.midY - badge.frame.height / 2)))
        group.add(badge)
      }
      let inset = radio.cell?.titleRect(forBounds: radio.bounds).minX ?? 22
      top = note(descriptions[idx], x: radio.frame.minX + inset - 2, top: radio.frame.minY - 4) - 20
    }
    divider(at: top)
    let info = NSImageView()
    info.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
    info.contentTintColor = Design.muted
    info.box(14, top - 32, 16, 16)
    group.add(info)
    note(L(mysql ? "catalog.scope" : "catalog.sqliteScope"), x: 36, top: top - 16)
  }
  private func showAdvanced() {
    heading("connection.encryption", top: 292)
    tls.title = L("connection.strict")
    checkbox(tls, 271)
    fileRow("connection.ca", ca, caBrowse, 227)
    caHint.box(108, 203, 469, 16)
    group.add(caHint)
    divider(at: 183)
    heading("connection.tunnel", top: 164)
    row("profiles.ssh", ssh, 101)
    note(L("profiles.sshHint"), x: 108, top: 93)
  }
  private func updateCertificateHelp(invalid: Bool = false) {
    let key = tls.state == .on ? "connection.caHint" : "connection.caDisabled"
    caHint.stringValue = L(invalid ? "connection.invalidCAFile" : key)
    caHint.textColor = invalid ? .systemRed : Design.muted
    ca.setAccessibilityHelp(caHint.stringValue)
    caBrowse.toolTip = caHint.stringValue
    ca.toolTip = ca.isEnabled && !ca.stringValue.isEmpty ? ca.stringValue : caHint.stringValue
  }
  @objc private func selectCertificate() {
    guard ca.isEnabled, let window = ca.window else { return }
    let dialog = Connections.filePanel(message: L("connection.chooseCA"))
    chooseCertificateFile(dialog, window) { [weak self] url in
      _ = self?.applyCertificate(url)
    }
  }
  private func applyCertificate(_ url: URL) -> Bool {
    guard !dismissed, manager?.editor === self, page == 2, ca.isEnabled, tls.state == .on,
      !saving, !testing, !uncertain
    else { return false }
    guard url.isFileURL,
      let file = try? url.resolvingSymlinksInPath().resourceValues(
        forKeys: [.isRegularFileKey]), file.isRegularFile == true
    else {
      updateCertificateHelp(invalid: true)
      return false
    }
    ca.stringValue = url.path
    updateCertificateHelp()
    changed()
    return true
  }
  @objc func selectFile() {
    guard let panel = manager?.hostWindow else { return }
    Connections.chooseSQLiteFile(in: panel) { [weak self] url in
      self?.path = url.path
      self?.file.stringValue = url.path
      self?.file.toolTip = url.path
      self?.refreshActions()
    }
  }
  @objc func environmentChanged() {
    let enforced = environmentNames[env.indexOfSelectedItem] == "Production"
    if enforced && !production {
      previousReadOnly = ro.state == .on
      ro.state = .on
    }
    if !enforced && production { ro.state = previousReadOnly ? .on : .off }
    production = enforced
    refreshActions()
    ro.isEnabled = !enforced && !testing && !saving
  }
  @objc func toggleTLS() {
    ro.isEnabled = !production && !testing && !saving
    ca.isEnabled = tls.state == .on && !testing && !saving && !uncertain
    caBrowse.isEnabled = ca.isEnabled
    updateCertificateHelp()
    password.isEnabled = keep.state != .on && !testing && !saving
    password.placeholderString = keep.state == .on ? "••••••••" : nil
    if keep.state == .on { password.stringValue = "" }
    refreshActions()
  }
  @objc func dismiss() {
    guard !saving else { return }
    // Disarm the commit before a discard alert can re-enter the event loop.
    pendingSave = false
    guard manager?.canSwitch() == true else { return }
    dismissed = true
    password.stringValue = ""
    manager?.finish(nil)
  }
  @objc func connect() {
    guard !saving, !testing, !uncertain else { return }
    if let original, !dirty, !original.flag("locked") {
      if manager?.embedded == true {
        submit(saveAfterTest: false, open: true)
      } else {
        manager?.finish(.open(original))
      }
      return
    }
    submit(saveAfterTest: true, open: true)
  }
  @objc func check() { submit(saveAfterTest: false, open: false) }
  @objc func storeOnly() {
    guard needsSave else { return }
    submit(saveAfterTest: true, open: false)
  }
  private func updateTransportNote() {
    let address = host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let direct = ssh.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let show =
      mysql && direct && tls.state == .off && !address.isEmpty
      && !["localhost", "127.0.0.1", "::1", "[::1]"].contains(address)
    transportIcon.isHidden = !show
    transportNote.isHidden = !show
    let busy = testing || saving
    status.box(busy ? 40 : 13, show ? 85 : 65, busy ? 532 : 557, show ? 34 : 48)
    spinner.box(13, show ? 99 : 94, 18, 18)
  }
  func update(_ message: String, error: Bool = false) {
    status.stringValue = message
    status.toolTip = message
    status.textColor = error ? .systemRed : successful ? Design.positive : .secondaryLabelColor
    let busy = testing || saving
    for case let control as NSControl in group.subviews
    where !(control is NSTextField && (control as? NSTextField)?.isEditable == false) {
      control.isEnabled = !busy
    }
    for button in pageButtons { button.isEnabled = !busy }
    toggleTLS()
    test.isEnabled = !busy
    cancel.isEnabled = !saving
    if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
  }
  func values() -> Object {
    let list = mysql ? DatabaseScope.parse(database.stringValue) ?? [] : []
    return [
      "name": name.stringValue,
      "host": host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
      "port": Int(port.stringValue) ?? 0, "user": user.stringValue,
      "database": list.first ?? "", "databases": list.count > 1 ? list : [],
      "environment": environmentNames[env.indexOfSelectedItem],
      "mode": loadingModes[modeIndex],
      "readonly": ro.state == .on, "tls": tls.state == .on && mysql,
      "ca": tls.state == .on ? ca.stringValue : "",
      "ssh": ssh.stringValue, "remember": remember.state == .on, "sqlite": path,
    ]
  }
  private func submit(saveAfterTest: Bool, open: Bool) {
    guard !testing, !saving, !dismissed, !(saveAfterTest && uncertain) else { return }
    retryConnection = false
    successful = false
    guard !mysql || DatabaseScope.parse(database.stringValue) != nil else {
      select(0)
      update(L("catalog.invalid"), error: true)
      return
    }
    let p = values()
    guard !p.str("name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !mysql
        || ((1...65535).contains(p.num("port")) && !p.str("user").isEmpty && !p.str("host").isEmpty)
    else {
      select(0)
      update(L("connection.invalid"), error: true)
      return
    }
    if p.str("environment") == "Production" && !p.flag("readonly") {
      select(0)
      update(L("ui.production_profiles_must_be_read_only"), error: true)
      return
    }
    if p.flag("tls") && !p.str("ssh").isEmpty {
      select(2)
      update(L("ui.use_direct_tls_or_ssh_separately"), error: true)
      return
    }
    let unlock = original?.flag("locked") == true && before.isEqual(to: p) && open
    if let original, saveAfterTest, !unlock {
      guard needsSave else { return }
      guard displayedAttached == attached else {
        update(L("profiles.stateChanged"))
        return
      }
      if presentationOnly {
        saving = true
        update(L("connection.saving"))
        commitProfile(
          [
            "op": "presentation", "id": original.str("id"), "revision": original.num("revision"),
            "viewRevision": original.num("viewRevision"), "name": p.str("name"),
            "mode": p.str("mode"),
          ], unlock: false, open: open)
        return
      }
      if attached {
        guard open, let manager else {
          update(L("profiles.attached"), error: true)
          return
        }
        manager.startDraft(in: manager.library.parent(original.str("id")))
        manager.showEditor(p, path: path, copy: true)
        manager.hostWindow.makeFirstResponder(manager.editor?.name)
        return
      }
    }
    if keep.state == .on,
      ["host", "user", "port", "tls", "ca", "ssh"].contains(where: {
        (before[$0] as? NSObject) != (p[$0] as? NSObject)
      })
    {
      select(0)
      update(L("profiles.password"), error: true)
      return
    }
    let localCopy = isCopy && saveAfterTest && !open
    if saveAfterTest, !unlock,
      original?.flag("mcp") == true
        && !alert(
          L("profiles.edit"), L("profiles.revoke"), confirm: L(open ? "ui.save_connect" : "ui.save")
        )
    {
      return
    }
    var request: Object = [
      "op": "test", "profile": p, "password": password.stringValue, "reuse": keep.state == .on,
    ]
    if let original {
      request["id"] = original.str("id")
      request["revision"] = original.num("revision")
      request["viewRevision"] = original.num("viewRevision")
    }
    if localCopy {
      if mysql && password.stringValue.isEmpty && !p.flag("remember") {
        request["op"] = "save_locked"
        request["password"] = nil
      }
      persist(request, unlock: false, open: false)
      return
    }
    pendingSave = saveAfterTest
    testing = true
    update(L("ui.connecting"))
    RPC.send(request) { [weak self] result in
      guard let self, !self.dismissed else { return }
      self.testing = false
      defer { self.manager?.replayWhenReady() }
      switch result {
      case .failure(let e):
        self.pendingSave = false
        self.retryConnection = open && !saveAfterTest
        self.update(connectionError(e), error: true)
      case .success:
        if !self.pendingSave {
          self.successful = true
          self.update(L("ui.connected"))
          if open, !saveAfterTest, let original = self.original {
            self.manager?.finish(.connected(original))
          }
          return
        }
        self.persist(request, unlock: unlock, open: open)
      }
    }
  }
  private func persist(_ request: Object, unlock: Bool, open: Bool) {
    self.saving = true
    self.update(L("connection.saving"))
    commitProfile(request, unlock: unlock, open: open)
  }
  private func commitProfile(_ request: Object, unlock: Bool, open: Bool) {
    var commit = request
    let presentation = request.str("op") == "presentation"
    let finishActive = presentation && attached && open
    if request.str("op") != "save_locked" && !presentation {
      commit["op"] = unlock ? "unlock" : self.original == nil ? "save" : "update"
    }
    if ["save", "save_locked"].contains(commit.str("op")), let manager, manager.owner != nil {
      commit["folder"] = manager.pendingFolder
    }
    if commit.str("op") == "update" {
      guard !attached else {
        saving = false
        pendingSave = false
        update(L("profiles.stateChanged"))
        return
      }
      commit["expectedMCP"] = original?.flag("mcp") ?? false
    }
    RPC.send(commit) { [weak self] reply in
      guard let self else { return }
      self.saving = false
      self.pendingSave = false
      defer { self.manager?.replayWhenReady() }
      do {
        let response = try reply.get()
        guard var profile = unlock ? self.original : response as? Object else {
          throw PierError(L("ui.outcome_unknown_verify_state"))
        }
        if request.str("op") == "save_locked" && !profile.flag("locked") {
          throw PierError(L("ui.outcome_unknown_verify_state"))
        }
        if unlock { profile["locked"] = false }
        if presentation {
          guard profile.str("id") == request.str("id"),
            profile.num("revision") == request.num("revision"),
            profile.num("viewRevision") == request.num("viewRevision") + 1,
            profile.str("mode") == request.str("mode"), profile.str("name") == request.str("name")
          else { throw PierError(L("ui.outcome_unknown_verify_state")) }
          for w in (NSApp.delegate as? App)?.windows ?? [] { w.applyPresentation(profile) }
        }
        self.manager?.owner?.reloadProfiles()
        if presentation && open {
          // Saving presentation fields never preflights credentials or remote transport.
          self.manager?.finish(finishActive ? nil : .open(profile))
          return
        }
        if profile.flag("credentialCleanupRequired") { notice(L("profiles.cleanup")) }
        self.manager?.saved(profile, connect: open, offline: self.isCopy && !open)
      } catch {
        self.uncertain = !((error as? PierError)?.serverReply ?? false)
        self.update(
          self.uncertain ? L("profiles.pending") : error.localizedDescription, error: true)
      }
    }
  }
}

func connectionError(_ error: Error) -> String {
  let reason = error.localizedDescription
  let lower = reason.lowercased()
  let key: String
  if lower.contains("1045") {
    key = "connection.auth"
  } else if lower.contains("timeout") || lower.contains("timed out") {
    key = "connection.timedOut"
  } else if lower.contains("certificate") {
    key = "connection.cert"
  } else {
    return reason
  }
  return L(key) + "\n" + reason
}
