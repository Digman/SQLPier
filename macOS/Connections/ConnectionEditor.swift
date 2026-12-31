import AppKit

/// The selected profile stays immutable until a single save operation succeeds.
/// A copy has no reference to the source's credential or MCP authorization.
final class ConnectionEditor: NSObject, NSTextFieldDelegate {
  weak var manager: Connections?
  private var probe = ConnectionProbe(nil)
  var path: String
  let original: Object?
  let isCopy: Bool
  let root = Panel(Design.canvas), group = Panel(Design.canvas)
  let name = field(), host = field("127.0.0.1"), port = field("3306"), user = field()
  lazy var passwordField = ConnectionPassword(self)
  var password: NSTextField { passwordField.input }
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
  let test = NSButton(), cancel = NSButton(), connectButton = Button("") {}, saveOnly = NSButton()
  lazy var more: Button = Button("", "chevron.down", tip: L("quick.more")) { [weak self] in
    guard let self else { return }
    self.connectionActions().popUp(positioning: nil, at: NSPoint(x: 0, y: -3), in: self.more)
  }
  private(set) var editRevision = 0
  let file = label("")
  private(set) var page = 0
  private(set) var pageButtons = [Button]()
  var testing = false, saving = false, dismissed = false, pendingSave = false, uncertain = false
  var successful = false
  private var production = false, autoReadOnly = false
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
  // A password alone can unlock a locked connection without editing it. Only an
  // explicit Save should turn that input into a versioned profile update.
  var needsSave: Bool {
    original == nil || profileChanged || (dirty && original?.flag("locked") != true)
  }
  private var hasLocalChanges: Bool { original == nil || dirty }
  var attached: Bool {
    guard let original, let app = NSApp.delegate as? App else { return false }
    return app.windows.contains { window in
      window.workspaces.contains { $0.profile.str("id") == original.str("id") }
    }
  }
  private var displayedAttached = false
  var presentationOnly: Bool {
    guard original != nil, keep.state == initialKeep, password.stringValue.isEmpty,
      !mysql || DatabaseScope.parse(database.stringValue) != nil
    else { return false }
    var actual = values()
    guard !before.isEqual(to: actual) else { return false }
    for key in ["name", "mode", "environment"] { actual[key] = before[key] }
    return before.isEqual(to: actual)
  }
  func refreshActions() {
    updateTransportNote()
    let enabled = !testing && !saving && !uncertain
    connectButton.isEnabled = enabled
    connectButton.refreshLocalHint()
    connectButton.setAccessibilityHelp(usesQuickConnect ? L("quick.hint") : L("ui.connect"))
    more.isEnabled = enabled && needsSave
    more.setAccessibilityLabel(L("quick.more"))
    saveOnly.isEnabled = enabled && hasLocalChanges
    saveOnly.toolTip = L("profiles.saveOnly")
    saveOnly.setAccessibilityHelp(saveOnly.toolTip)
    let inline = manager?.embedded == true
    cancel.isHidden = inline && !dirty && original != nil && !testing && !uncertain
    let row = DialogActions(width: root.bounds.width, centerY: 29)
    let actions: [(NSButton, CGFloat)] = [(cancel, 92), (saveOnly, 92), (connectButton, 92), (more, 30)]
    row.trailing(actions.filter { !$0.0.isHidden })
    row.leading([(test, 118)])
  }
  private func changed() {
    passwordField.refresh()
    editRevision += 1
    if !dirty { manager?.replayWhenReady() }
    guard !testing && !saving && !uncertain else { return }
    successful = false
    probe = ConnectionProbe(nil)
    showUsage()
  }

  func refreshUsage() {
    guard !dismissed, !testing, !saving, !uncertain, original != nil else { return }
    if displayedAttached != attached { showUsage() }
  }

  func showUsage() {
    displayedAttached = attached
    if presentationOnly {
      update(L("profiles.display"))
    } else if displayedAttached && hasLocalChanges {
      update(L("profiles.futureOnly"))
    } else if usesQuickConnect {
      update(isCopy ? L("profiles.noSecret") : L(original == nil ? "quick.hint" : "quick.draft"))
    } else if original?.flag("mcp") == true {
      update(L("profiles.revoke"))
    } else if original?.flag("locked") == true {
      update(L("ui.unlock_this_profile_with_its_password"))
    } else {
      update("")
    }
  }
  func controlTextDidChange(_ n: Notification) {
    if n.object as? NSTextField === ca { updateCertificateHelp() }
    changed()
  }
  @objc func optionChanged(_ sender: NSControl) {
    if sender === ro { autoReadOnly = false }
    changed()
  }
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
    if original == nil { caption.stringValue = L(duplicate ? "profiles.add" : "quick.title") }
    if !manager.pendingFolder.isEmpty {
      let path = manager.library.path(manager.pendingFolder)
      caption.stringValue = [caption.stringValue, path].filter { !$0.isEmpty }.joined(
        separator: " · ")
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
    let noteHeight = ceil(transportNote.intrinsicContentSize.height)
    transportNote.box(36, transportIcon.frame.midY - noteHeight / 2, 532, noteHeight)
    transportNote.toolTip = transportNote.stringValue
    transportNote.textColor = .secondaryLabelColor
    for (button, key, action) in [
      (test, "ui.test", #selector(check)), (cancel, "ui.cancel", #selector(dismiss)),
      (saveOnly, "ui.save", #selector(storeOnly)),
      (connectButton, "ui.connect", #selector(connect)),
    ] {
      button.title = L(key)
      button.bezelStyle = .rounded
      button.target = self
      button.action = action
    }
    connectButton.style = .primary
    connectButton.setAccessibilityLabel(L("ui.connect"))
    more.style = .primary
    more.iconSize = 12
    cancel.useLocalKey("\u{1b}")
    connectButton.useLocalKey("\r")
    let line = Panel(Design.rule)
    line.box(12, 59, 565, 1)
    root.add(
      icon, title, caption, rule, group, spinner, status, transportIcon, transportNote, line, test,
      cancel, saveOnly, connectButton, more)
    env.target = self
    env.action = #selector(environmentChanged)
    environmentChanged()
    before = values() as NSDictionary
    select(0)
    showUsage()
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
    passwordField.hide()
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
        row("ui.password", password, 129, 469 - ToolbarGeometry.button - 8)
        passwordField.attach(to: group)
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
      self?.changed()
    }
  }
  @objc func environmentChanged() {
    let next = environmentNames[env.indexOfSelectedItem] == "Production"
    if next != production {
      // 已保存的权限是显式选择。只在新选生产时默认勾选，离开时仅撤销自动勾选。
      if next && ro.state == .off && (before.count != 0 || original == nil) {
        ro.state = .on
        autoReadOnly = true
      } else if !next && autoReadOnly {
        ro.state = .off
        autoReadOnly = false
      }
      production = next
    }
    if before.count == 0 { refreshActions() } else { changed() }
  }
  @objc func toggleTLS() {
    ro.isEnabled = !testing && !saving && !uncertain
    ca.isEnabled = tls.state == .on && !testing && !saving && !uncertain
    caBrowse.isEnabled = ca.isEnabled
    updateCertificateHelp()
    passwordField.refresh()
    refreshActions()
  }
  @objc func dismiss() {
    guard !saving else { return }
    // Disarm the commit before a discard alert can re-enter the event loop.
    pendingSave = false
    guard manager?.canSwitch() == true else { return }
    discardPassword()
    manager?.finish(nil)
  }
  func discardPassword() {
    dismissed = true
    passwordField.hide()
    password.stringValue = ""
  }
  var usesQuickConnect: Bool { original == nil || needsSave }

  @objc func connect() {
    guard !saving, !testing, !uncertain, !dismissed else { return }
    if usesQuickConnect {
      submit(.quick)
    } else if let original, !original.flag("locked"), manager?.embedded != true {
      manager?.finish(.open(original))
    } else {
      submit(.connect)
    }
  }

  func connectionActions() -> NSMenu {
    let menu = NSMenu()
    let revision = editRevision
    menu.entry("ui.save_connect", "externaldrive", needsSave) { [weak self] in self?.saveAndConnect() }
    menu.requireTarget { [weak self] in
      guard let self else { return false }
      return self.manager?.editor === self && self.editRevision == revision && self.more.isEnabled
    }
    return menu
  }

  func saveAndConnect() {
    guard needsSave else { return }
    submit(.saveAndConnect)
  }
  @objc func check() { submit(.test) }
  @objc func storeOnly() {
    guard hasLocalChanges else { return }
    submit(.save)
  }

  private enum Action { case test, save, connect, quick, saveAndConnect }
  private func updateTransportNote() {
    let address = host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let direct = ssh.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let show =
      mysql && direct && tls.state == .off && !address.isEmpty
      && !["localhost", "127.0.0.1", "::1", "[::1]"].contains(address)
    transportIcon.isHidden = !show
    transportNote.isHidden = !show
    let busy = testing || saving
    let available: CGFloat = busy ? 532 : 557
    let center: CGFloat = show ? 102 : 89
    status.lineBreakMode = .byWordWrapping
    status.preferredMaxLayoutWidth = available
    let height = min(show ? 34 : 48, ceil(status.intrinsicContentSize.height))
    status.box(busy ? 40 : 13, center - height / 2, available, height)
    spinner.box(13, status.frame.midY - 9, 18, 18)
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
  func sameEndpoint(_ target: Object) -> Bool {
    ["host", "user", "port", "tls", "ca", "ssh"].allSatisfy {
      (before[$0] as? NSObject) == (target[$0] as? NSObject)
    }
  }
  private func submit(_ action: Action) {
    guard !testing, !saving, !dismissed, manager?.owner?.reopening != true, !uncertain || action == .test else { return }
    passwordField.hide()
    let unlock = action == .connect && original?.flag("locked") == true
    let shouldSave = action == .save || action == .saveAndConnect || unlock
    let open = action != .test && action != .save
    successful = false
    probe = ConnectionProbe(nil)
    guard !mysql || DatabaseScope.parse(database.stringValue) != nil else {
      select(0)
      update(L("catalog.invalid"), error: true)
      return
    }
    var p = values()
    if action == .quick || action == .test {
      p["remember"] = false
      if p.str("name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        p["name"] = mysql ? p.str("host") : URL(fileURLWithPath: path).lastPathComponent
      }
    }
    guard !p.str("name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !mysql
        || ((1...65535).contains(p.num("port")) && !p.str("user").isEmpty && !p.str("host").isEmpty)
    else {
      select(0)
      update(L("connection.invalid"), error: true)
      return
    }
    if p.flag("tls") && !p.str("ssh").isEmpty {
      select(2)
      update(L("ui.use_direct_tls_or_ssh_separately"), error: true)
      return
    }
    if let original, shouldSave, !unlock {
      guard open ? needsSave : hasLocalChanges else { return }
      if presentationOnly {
        var change: Object = [
          "op": "presentation", "id": original.str("id"), "revision": original.num("revision"),
          "viewRevision": original.num("viewRevision"), "name": p.str("name"), "mode": p.str("mode"),
        ]
        if original.str("environment") != p.str("environment") {
          change["environment"] = p.str("environment")
        }
        persist(change, unlock: false, open: open)
        return
      }
    }
    if keep.state == .on, !sameEndpoint(p) {
      select(0)
      update(L("profiles.password"), error: true)
      return
    }
    if action == .quick, keep.state == .on, original?.flag("readonly") == true, !p.flag("readonly") {
      select(0)
      update(L("quick.access"), error: true)
      return
    }
    let saveLocally = action == .save
    if saveLocally, mysql, let original, keep.state != .on, password.stringValue.isEmpty {
      guard !original.flag("locked") else {
        update(L("profiles.needPassword"), error: true)
        return
      }
      guard CompactAlert(L("profiles.saveEmpty"), L("profiles.emptyPassword"),
        confirm: L("profiles.saveEmpty"), destructive: true).run() else { return }
    }
    if shouldSave, !unlock,
      original?.flag("mcp") == true
        && !alert(
          L("profiles.edit"), L("profiles.revoke"), confirm: L(open ? "ui.save_connect" : "ui.save")
        )
    {
      return
    }
    guard !dismissed, !saving, !testing else { return }
    var request: Object = [
      "profile": p, "password": password.stringValue, "reuse": mysql && keep.state == .on,
    ]
    if let original {
      request["id"] = original.str("id")
      request["revision"] = original.num("revision")
      request["viewRevision"] = original.num("viewRevision")
    }
    if saveLocally {
      if original == nil && mysql && password.stringValue.isEmpty && !p.flag("remember") {
        request["op"] = "save_locked"
        request["password"] = nil
      }
      persist(request, unlock: false, open: false)
      return
    }
    request["prepareCatalog"] = open && mysql && p.str("mode") != "Manual"
    if action == .quick {
      request["op"] = "quickOpen"
      openQuick(request)
      return
    }
    request["op"] = "test"
    request["includeVersion"] = true
    pendingSave = shouldSave
    testing = true
    update(L("ui.connecting"))
    RPC.send(request) { [weak self] result in
      guard let self, !self.dismissed else { return }
      self.testing = false
      defer { self.manager?.replayWhenReady() }
      switch result {
      case .failure(let e):
        self.pendingSave = false
        self.update(connectionError(e), error: true)
      case .success(let reply):
        self.probe = ConnectionProbe(reply)
        if !self.pendingSave {
          self.successful = !shouldSave
          self.update(L(shouldSave ? "profiles.saveCancelled" : "ui.connected"))
          if open, !shouldSave, let original = self.original {
            self.manager?.finish(.connected(self.probe.workspaceProfile(original)))
          }
          return
        }
        self.persist(request, unlock: unlock, open: open)
      }
    }
  }
  private func openQuick(_ request: Object) {
    let revision = editRevision
    testing = true
    update(L("ui.connecting"))
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try WorkspaceConnection.quick(request) }
      DispatchQueue.main.async {
        guard let self, !self.dismissed, let manager = self.manager, manager.editor === self else { return }
        self.testing = false
        defer { manager.replayWhenReady() }
        guard revision == self.editRevision, let owner = manager.owner,
          owner.connectionManager === manager, (NSApp.delegate as? App)?.terminating == false
        else { self.update(L("profiles.stateChanged")); return }
        switch result {
        case .success(let connection): manager.finish(.quick(connection))
        case .failure(let error): self.update(connectionError(error), error: true)
        }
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
    if request.str("op") != "save_locked" && !presentation {
      commit["op"] = unlock ? "unlock" : self.original == nil ? "save" : "update"
    }
    if ["save", "save_locked"].contains(commit.str("op")), let manager, manager.owner != nil {
      commit["folder"] = manager.pendingFolder
    }
    if commit.str("op") == "update" {
      commit["accessRevision"] = original?.num("accessRevision") ?? 0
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
        if commit.str("op") == "update" {
          guard let target = request["profile"] as? Object, profile.str("id") == request.str("id"),
            profile.num("revision") == request.num("revision") + 1, !profile.flag("mcp"),
            profile.flag("readonly") == target.flag("readonly"), profile.lite == target.lite,
            profile.str("environment") == target.str("environment")
          else { throw PierError(L("ui.outcome_unknown_verify_state")) }
          let app = NSApp.delegate as? App
          for window in app?.windows ?? [] { window.favoriteUpdated(profile) }
          app?.refreshVisibleAccess()
        }
        if presentation {
          guard profile.str("id") == request.str("id"),
            profile.num("revision") == request.num("revision"),
            profile.num("viewRevision") == request.num("viewRevision") + 1,
            profile.str("mode") == request.str("mode"), profile.str("name") == request.str("name"),
            profile.str("environment") == (request["environment"] as? String ?? self.original?.str("environment"))
          else { throw PierError(L("ui.outcome_unknown_verify_state")) }
          for w in (NSApp.delegate as? App)?.windows ?? [] { w.applyPresentation(profile) }
          (NSApp.delegate as? App)?.refreshVisibleAccess()
        }
        self.manager?.owner?.reloadProfiles()
        if presentation && open {
          // Saving presentation fields never preflights credentials or remote transport.
          self.manager?.finish(.open(profile))
          return
        }
        if profile.flag("credentialCleanupRequired") { notice(L("profiles.cleanup")) }
        self.manager?.saved(profile, connect: open, offline: self.isCopy && !open, probe: self.probe)
      } catch {
        self.uncertain = !((error as? PierError)?.serverReply ?? false)
        self.update(
          self.uncertain ? L("profiles.pending") : error.localizedDescription, error: true)
      }
    }
  }
}

/// Probe results live only for the transition to the new workspace. A legacy
/// service can return a boolean and the directory opens on its usual path.
struct ConnectionProbe {
  private let version: String
  private let ticket: String
  init(_ response: Any?) {
    let data = response as? Object
    version = data?.str("serverVersion") ?? ""
    ticket = data?.str("catalogTicket") ?? ""
  }
  func workspaceProfile(_ profile: Object) -> Object {
    var result = profile
    result["serverVersion"] = version.isEmpty ? nil : version
    result["catalogTicket"] = ticket.isEmpty ? nil : ticket
    return result
  }
}

enum ConnectionIssue: String {
  case authentication = "connection.auth"
  case tls = "connection.cert"
  case timeout = "connection.timedOut"
  case dns = "connection.dns"
  case ssh = "connection.sshError"
  case tcp = "connection.tcp"
  case database = "connection.schema"
  case transport = "connection.interrupted"
  static func diagnose(_ text: String) -> Self? {
    let lower = text.lowercased()
    func has(_ strings: [String]) -> Bool { strings.contains(where: lower.contains) }
    if has(["ssh", "port forwarding", "隧道"]) { return .ssh }
    if has(["1045", "access denied for user", "密码错误"]) { return .authentication }
    if has(["1049", "1044", "unknown database", "no database selected"]) { return .database }
    if has(["certificate", "ssl handshake", "tls handshake", "证书"]) { return .tls }
    if has(["name or service not known", "nodename nor servname", "resolve host",
            "lookup address", "getaddrinfo", "dns", "域名解析"]) { return .dns }
    if has(["timeout", "timed out", "超时"]) { return .timeout }
    if has(["connection refused", "network is unreachable", "no route to host",
            "can't connect to mysql server", "拒绝连接"]) { return .tcp }
    if has(["unexpected eof", "connection reset", "broken pipe", "server has gone away",
            "lost connection", "请求断开"]) { return .transport }
    return nil
  }
}

func connectionError(_ error: Error) -> String {
  let reason = error.localizedDescription
  guard let cause = ConnectionIssue.diagnose(reason) else { return reason }
  let tip = L(cause.rawValue)
  return reason == tip ? reason : tip + "\n" + reason
}
