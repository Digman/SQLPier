import AppKit

enum Preferences {
  static let storage = UserDefaults.standard
  static var hints: Bool { storage.object(forKey: "showHints") as? Bool ?? true }
  static var sample: Bool { storage.object(forKey: "openSample") as? Bool ?? false }
  static var numbers: Bool { storage.object(forKey: "showNumbers") as? Bool ?? true }
  static var menuBar: Bool { storage.object(forKey: "showStatusMenu") as? Bool ?? true }
  static var insertName: Bool { storage.bool(forKey: "insertObjectName") }
  static var prettyJSON: Bool { storage.object(forKey: "prettyJSON") as? Bool ?? true }
  static var indent: Int {
    let n = storage.integer(forKey: "indent")
    return [2, 4].contains(n) ? n : 0
  }
  static var size: CGFloat { TextRole.sql.font.pointSize }
  static let themes = [
    ("system", "ui.system_appearance"), ("light", "ui.light"), ("dark", "ui.dark"),
  ]
  private static var previewTheme: String?
  private static var previewRows: Int?
  private static var regularRowSize = 21
  static var theme: String {
    let value = previewTheme ?? storage.string(forKey: "theme")
    return themes.first(where: { $0.0 == value })?.0 ?? "system"
  }
  static var rows: CGFloat {
    let size = previewRows ?? storage.integer(forKey: "rowSize")
    return [21, 17, 28].contains(size) ? CGFloat(size) : 21
  }
  static func chooseTheme(_ value: String) {
    guard themes.contains(where: { $0.0 == value }) else { return }
    if previewFolder == nil { storage.set(value, forKey: "theme") } else { previewTheme = value }
    setAppearance(value)
  }
  static func chooseRows(_ value: Int) {
    guard [21, 17, 28].contains(value) else { return }
    if rows != 17 { regularRowSize = Int(rows) }
    if previewFolder == nil { storage.set(value, forKey: "rowSize") } else { previewRows = value }
    refresh()
  }
  static func toggleCompact() { chooseRows(rows == 17 ? regularRowSize : 17) }
  static var vertical: Bool { storage.object(forKey: "showGrid") as? Bool ?? true }
  static var striped: Bool { storage.object(forKey: "stripe") as? Bool ?? true }
  static func setAppearance(_ name: String) {
    NSApp.appearance =
      name == "dark"
      ? NSAppearance(named: .darkAqua) : name == "light" ? NSAppearance(named: .aqua) : nil
  }
  static func refresh() {
    setAppearance(theme)
    for w in (NSApp.delegate as? App)?.windows ?? [] {
      w.importSheet?.sample.table.applyResultFont()
      for panel in w.toolsOpen {
        (panel.controller as? Structure)?.grid.table.applyResultFont(minimum: 26)
      }
      for ws in w.workspaces {
        ws.applyTreeFont()
        for tab in ws.tabs { tab.applyPreferences() }
      }
    }
  }
}

extension QueryPane {
  func applyPreferences() {
    let face = TextRole.sql.font
    if editor.font != face || editor.typingAttributes[.font] as? NSFont != face {
      editor.font = face
      editor.typingAttributes[.font] = face
      editor.highlight()
    }
    detail.font = TextRole.result.font
    fieldSheet?.applyFont()
    preview.table.applyResultFont()
    exportSheet?.preview.table.applyResultFont()
    editor.textContainerInset.width = Preferences.numbers ? Design.size("editor", "gutter", 37) : 8
    editor.needsDisplay = true
    grid.applyResultFont()
    grid.usesAlternatingRowBackgroundColors = Preferences.striped
    grid.gridStyleMask =
      Preferences.vertical
      ? [.solidHorizontalGridLineMask, .solidVerticalGridLineMask] : [.solidHorizontalGridLineMask]
    preview.table.usesAlternatingRowBackgroundColors = grid.usesAlternatingRowBackgroundColors
    preview.table.gridStyleMask = grid.gridStyleMask
    marks.needsDisplay = true
    layoutRegions()
  }
}

final class Settings: NSWindowController, NSWindowDelegate {
  let root = Panel(.windowBackgroundColor)
  private let side = Panel(Design.surface), pane = Panel(.windowBackgroundColor),
    body = Panel(.clear)
  private let heading = label("", InterfaceType.pageTitle, .semibold)
  let sections = [
    "settings.general", "settings.editor", "settings.table", "settings.mcp", "settings.shortcuts",
    "fonts.title",
  ]
  private let symbols = [
    "gearshape", "chevron.left.forwardslash.chevron.right", "tablecells",
    "point.3.connected.trianglepath.dotted", "keyboard", "textformat",
  ]
  private var navigation = [Button]()
  private let version = label("", 11)
  private lazy var guide = Button(L("ui.user_guide"), "questionmark.circle") {
    guard let app = NSApp.delegate as? App else { return }
    app.guide.showWindow(nil)
    app.guide.window?.makeKeyAndOrderFront(nil)
  }
  lazy var keyboard = KeyboardPane()
  var page = 0, subpage = 0, epoch = 0
  let access = MCPAccess()
  var records: [Object] { access.records }
  var ready = false
  private var preview: PreviewGrid?
  private var choices = [ThemeChoice]()
  private(set) var previewScroll: NSScrollView?
  private var previewTop: CGFloat = 0
  private(set) var fontControls = [TextRole: FontControl]()

  convenience init() {
    let w = NSWindow(
      contentRect: .init(x: 0, y: 0, width: 886, height: 544),
      styleMask: [.titled, .closable, .resizable],
      backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    w.contentMinSize = .init(width: 840, height: 504)
    self.init(window: w)
    w.contentView = root
    w.delegate = self
    w.title = L("settings.title")
    w.center()
    side.edges = .maxXEdge
    root.add(side, pane)
    pane.add(heading, body)
    let image = NSImageView(image: NSApp.applicationIconImage)
    image.imageScaling = .scaleProportionallyUpOrDown
    image.box(11, root.bounds.height - 64, 49, 49)
    image.autoresizingMask = [.minYMargin]
    let name = label("SQLPier", InterfaceType.panelTitle, .semibold)
    name.box(65, root.bounds.height - 40, 112, 22)
    name.autoresizingMask = [.minYMargin]
    version.stringValue =
      (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
    version.textColor = Design.muted
    version.box(65, root.bounds.height - 55, 110, 16)
    version.autoresizingMask = [.minYMargin]
    side.frame = .init(x: 0, y: 0, width: 180, height: root.bounds.height)
    side.add(image, name, version)
    for i in [0, 1, 2, 5, 4, 3] {
      let button = Button(L(sections[i]), symbols[i]) { [weak self] in self?.display(i) }
      button.tag = i
      button.alignsLeading = true
      button.font = .systemFont(ofSize: 13, weight: .medium)
      button.contentTintColor = Design.accent
      navigation.append(button)
      side.add(button)
    }
    guide.alignsLeading = true
    side.add(guide)
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }

  func present(_ index: Int) {
    display(index)
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { !access.busy }

  func display(_ index: Int) {
    guard !access.busy, sections.indices.contains(index) else { return }
    if page == 4 { keyboard.cancel() }
    epoch += 1
    page = index
    ready = false
    for button in navigation {
      button.selected = button.tag == index
      button.setAccessibilityValue(button.selected ? 1 : 0)
    }
    heading.stringValue = L(sections[index])
    body.subviews.forEach { $0.removeFromSuperview() }
    preview = nil
    previewScroll = nil
    fontControls.removeAll()
    choices = []

    layout()
    switch index {
    case 5: typography()
    case 3: mcp()
    case 4:
      body.add(keyboard.root)
      keyboard.reload(select: keyboard.current)
      ready = true
    default: preferences()
    }
    layout()
    window?.recalculateKeyViewLoop()
  }

  private func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let sideWidth: CGFloat = 180
    side.box(0, 0, sideWidth, h)
    for (i, button) in navigation.enumerated() {
      button.box(10, h - 111 - CGFloat(i * 37), sideWidth - 20, 33)
    }
    guide.box(10, 13, sideWidth - 20, 31)
    pane.box(sideWidth, 0, w - sideWidth, h)
    let padding: CGFloat = page == 4 || page == 3 ? 20 : 28
    heading.box(padding, h - 44, pane.bounds.width - padding * 2, 27)
    if page == 3 && subpage != 0 {
      body.box(floor((pane.bounds.width - 656) / 2), h - 480, 656, 426)
    } else {
      body.box(padding, 14, pane.bounds.width - padding * 2, h - 72)
    }
    if page == 4 {
      keyboard.root.frame = body.bounds
      keyboard.layout()
    }
    if !choices.isEmpty {
      let third = floor((body.bounds.width - 20) / 3)
      for (i, b) in choices.enumerated() {
        b.box(CGFloat(i) * (third + 10), body.bounds.height - 140, third, 116)
      }
    }
    if let box = previewScroll {
      box.box(0, 6, body.bounds.width, body.bounds.height - previewTop - 6)
      if let text = box.documentView as? Editor {
        text.frame.size.width = box.contentView.bounds.width
      }
      if let view = preview {
        let available = box.contentView.bounds.width - 22
        for (idx, col) in view.table.tableColumns.enumerated() {
          col.width = floor(available * [0.14, 0.25, 0.22, 0.19, 0.20][idx])
        }
      }
    }
  }
  private func section(_ title: String, top: CGFloat) {
    let caption = label(L(title), 13, .semibold)
    caption.box(0, body.bounds.height - top - 20, body.bounds.width, 20)
    caption.autoresizingMask = [.width, .minYMargin]
    body.add(caption)
  }
  @discardableResult
  private func group(top: CGFloat, _ populate: (SettingGroup) -> Void) -> CGFloat {
    let card = SettingGroup(width: body.bounds.width)
    populate(card)
    card.frame.origin.y = body.bounds.height - top - card.frame.height
    body.add(card)
    return top + card.frame.height
  }

  private func previewGroup(_ populate: (SettingGroup) -> Void) {
    let sampleTop = group(top: 4, populate) + 20
    section("settings.sample", top: sampleTop)
    previewTop = sampleTop + 31
  }

  private func fontControl(_ role: TextRole) -> FontControl {
    let control = FontControl(role)
    control.changed = { [weak self] in
      guard let self else { return }
      self.display(self.page)
    }
    fontControls[role] = control
    return control
  }

  private func typography() {
    group(top: 4) { card in
      for role in TextRole.allCases {
        card.row(role.label, fontControl(role), width: 340, height: 50)
      }
    }
    section("settings.sample", top: 174)
    let samples = SettingGroup(width: body.bounds.width)
    for role in TextRole.allCases {
      let view = label("")
      switch role {
      case .sql: view.stringValue = "SELECT `名称`, price FROM orders;"
      case .result: view.stringValue = "1024    林晓    Hong Kong    138.00"
      case .browser: view.stringValue = "sales   /   orders   /   订单编号"
      }
      view.font = role.font
      view.textColor = role == .sql ? Design.accent : Design.text
      view.toolTip = view.stringValue
      view.lineBreakMode = .byTruncatingTail
      samples.row(role.label, view, width: body.bounds.width - 163, height: 49)
      view.autoresizingMask = [.width]
      let height = max(role.style.lineHeight + 3, 28)
      view.frame.origin.y -= (height - view.frame.height) / 2
      view.frame.size.height = height
    }
    samples.frame.origin.y = body.bounds.height - 203 - samples.frame.height
    body.add(samples)
    let note = NSTextField(wrappingLabelWithString: L("fonts.caption"))
    note.font = .systemFont(ofSize: 12)
    note.textColor = .secondaryLabelColor
    note.box(3, body.bounds.height - 403, body.bounds.width - 193, 36)
    note.autoresizingMask = [.width, .minYMargin]
    let reset = NSButton(title: L("fonts.reset"), target: self, action: #selector(resetFonts))
    reset.box(body.bounds.width - 180, body.bounds.height - 399, 181, 34)
    reset.autoresizingMask = [.minXMargin, .minYMargin]
    body.add(note, reset)
    ready = true
  }

  @objc func resetFonts() {
    Preferences.restoreFonts()
    display(5)
  }

  private func preferences() {
    switch page {
    case 0:
      section("settings.appearance", top: 0)
      let active = Preferences.theme
      for (style, key) in Preferences.themes {
        let preview = ThemeChoice(
          style: style, name: L(key), selected: active == style, target: self,
          action: #selector(selectTheme(_:)))
        choices.append(preview)
        body.add(preview)
      }
      section("settings.startup", top: 164)
      group(top: 191) { panel in
        let packs = Language.packs
        let selected = Preferences.storage.string(forKey: "language") ?? Language.chosen
        panel.row(
          "ui.language",
          option(
            [L("ui.system_default")] + packs.map(\.nativeName), ["system"] + packs.map(\.locale),
            "language", selected))
        panel.row("settings.demo", toggle("openSample", Preferences.sample), width: 40)
        panel.row("status.visible", toggle("showStatusMenu", Preferences.menuBar), width: 40)
        panel.row(
          "settings.insertName", toggle("insertObjectName", Preferences.insertName), width: 40)
      }
      let footer = NSTextField(wrappingLabelWithString: L("settings.apply"))
      footer.font = .systemFont(ofSize: 12)
      footer.textColor = .secondaryLabelColor
      footer.box(3, body.bounds.height - 423, body.bounds.width - 8, 36)
      footer.autoresizingMask = [.width, .minYMargin]
      body.add(footer)
    case 1:
      previewGroup { card in
        card.row(
          "settings.tab",
          option(
            [L("settings.tabChar"), L("settings.twoSpaces"), L("settings.fourSpaces")],
            ["0", "2", "4"], "indent", String(Preferences.indent)))
        card.row("settings.lines", toggle("showNumbers", Preferences.numbers), width: 40)
        card.row("settings.tips", toggle("showHints", Preferences.hints), width: 40)
      }
      let text = Editor()
      text.isRichText = false
      text.isEditable = false
      text.font = TextRole.sql.font
      text.backgroundColor = Design.canvas
      text.textColor = Design.text
      text.string =
        "SELECT id, customer, amount\nFROM orders\nWHERE status = 'Paid'  -- 已付款\nORDER BY amount DESC\nLIMIT 25;"
      text.textContainerInset = .init(width: Preferences.numbers ? 36 : 8, height: 12)
      text.autoresizingMask = [.width]
      text.isVerticallyResizable = true
      text.textContainer?.widthTracksTextView = true
      let box = scrollPane(text, horizontal: false)
      box.borderType = .lineBorder
      previewScroll = box
      body.add(box)
      text.frame = NSRect(x: 0, y: 0, width: body.bounds.width, height: 200)
      text.highlight()
    default:
      previewGroup { card in
        card.row(
          "settings.height",
          option(
            [L("settings.tight"), L("settings.standard"), L("settings.air")], ["17", "21", "28"],
            "rowSize", String(Int(Preferences.rows))))
        card.row("settings.grid", toggle("showGrid", Preferences.vertical), width: 40)
        card.row("settings.stripe", toggle("stripe", Preferences.striped), width: 40)
        card.row("settings.pretty", toggle("prettyJSON", Preferences.prettyJSON), width: 40)
      }
      let sample = PreviewGrid()
      preview = sample
      sample.table.rowHeight = Preferences.gridHeight
      sample.table.gridStyleMask =
        Preferences.vertical
        ? [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
        : [.solidHorizontalGridLineMask]
      sample.table.usesAlternatingRowBackgroundColors = Preferences.striped
      sample.set([
        "columns": ["id", "customer", "region", "amount", "status"],
        "rows": [
          ["1024", "林晓", "Hong Kong", "138.00", "Paid"],
          ["1025", "Mira", "Seattle", "42.60", "Pending"],
          ["1026", "Theo", "Berlin", "201.99", "Paid"],
          ["1027", "Jordan", "Paris", "68.00", "Refunded"],
          ["1028", "Noah", "Shanghai", "120.00", "Paid"],
          ["1029", "Yuki", "Tokyo", "52.90", "Pending"],
        ],
      ])
      sample.boxView.borderType = .lineBorder
      sample.boxView.hasHorizontalScroller = false
      previewScroll = sample.boxView
      body.add(sample.boxView)
    }
    ready = true
  }

  func windowDidResignKey(_ notification: Notification) { if page == 4 { keyboard.cancel() } }
  func captureKey(_ event: NSEvent) -> Bool {
    guard page == 4, window?.isKeyWindow == true, event.window === window else { return false }
    return keyboard.capture(event)
  }
  @objc func selectTheme(_ control: ThemeChoice) {
    Preferences.chooseTheme(control.styleName)
    display(0)
  }
  func option(_ titles: [String], _ values: [String], _ key: String, _ value: String)
    -> NSPopUpButton
  {
    let control = popup(titles)
    for (index, item) in control.itemArray.enumerated() { item.representedObject = values[index] }
    control.selectItem(at: values.firstIndex(of: value) ?? 0)
    control.target = self
    control.action = #selector(onOption(_:))
    control.identifier = .init(key)
    return control
  }
  func toggle(_ id: String, _ checked: Bool) -> NSSwitch {
    let control = NSSwitch()
    control.target = self
    control.action = #selector(onToggle(_:))
    control.state = checked ? .on : .off
    control.identifier = .init(id)
    return control
  }
  @objc func onOption(_ control: NSPopUpButton) {
    guard let key = control.identifier?.rawValue,
      let value = control.selectedItem?.representedObject as? String
    else { return }
    if key == "rowSize", let size = Int(value) {
      Preferences.chooseRows(size)
      display(page)
      return
    }
    if key == "indent" {
      Preferences.storage.set(Int(value), forKey: key)
    } else {
      Preferences.storage.set(value, forKey: key)
    }
    Preferences.refresh()
    display(page)
  }
  @objc func onToggle(_ control: NSSwitch) {
    guard let key = control.identifier?.rawValue else { return }
    if key == "showStatusMenu" {
      (NSApp.delegate as? App)?.statusMenu.install(control.state == .on)
    }
    if previewFolder == nil { Preferences.storage.set(control.state == .on, forKey: key) }
    Preferences.refresh()
    display(page)
  }
  func note(_ message: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
    let n = NSTextField(wrappingLabelWithString: message)
    n.textColor = .secondaryLabelColor
    n.font = .systemFont(ofSize: 12)
    n.box(x, y, w, h)
    body.add(n)
  }
  func mcp() {
    let version = label(L("settings.service"), InterfaceType.panelTitle, .semibold)
    let refresh = Button(L("ui.refresh"), "arrow.clockwise") { [weak self] in self?.display(3) }
    refresh.box(536, 377, 106, 28)
    let restart = Button(L("profiles.relaunch")) { [weak self] in self?.restart() }
    restart.box(367, 377, 168, 28)
    body.add(restart)
    version.box(28, 380, 333, 22)
    let nav = NSSegmentedControl(
      labels: [L("settings.scope"), L("settings.access"), L("settings.task")],
      trackingMode: .selectOne, target: self, action: #selector(onSubpage(_:)))
    nav.selectedSegment = subpage
    nav.box(25, 332, 606, 30)
    nav.segmentDistribution = .fillEqually
    body.add(version, refresh, nav)
    let token = epoch
    RPC.send(["op": "ping"]) { [weak self, weak version] response in
      guard let self, self.epoch == token else { return }
      switch response {
      case .success(let v):
        guard let r = v as? Object, ProfileAvailability(r) != .unknown else {
          let error = L("perf.checkFailed")
          version?.stringValue = error
          version?.toolTip = error
          version?.textColor = .systemRed
          if self.subpage == 0 { self.access.unavailable(error) }
          return
        }
        version?.stringValue =
          "●  " + L("settings.active") + "  ·  SQLPier " + r.str("version") + "  ·  PID "
          + String(r.num("pid"))
        version?.textColor = Design.positive
        version?.toolTip = version?.stringValue
        let status = ProfileAvailability(r, writableEditor: true)
        if case .unsupported = status, let warning = status.warning {
          version?.stringValue = "SQLPier " + r.str("version") + "  ·  " + L("perf.legacyBadge")
          version?.textColor = .systemOrange
          version?.toolTip = warning + "\n" + L("perf.needRestart")
        }
        if self.subpage == 0 {
          self.access.load()
        }
      case .failure(let e):
        if self.subpage == 0 { self.access.unavailable(e.localizedDescription) }
        version?.stringValue = e.localizedDescription
        version?.textColor = .systemRed
      }
    }
    if subpage == 0 {
      let w = body.bounds.width
      let h = body.bounds.height
      version.box(2, h - 27, w - 292, 23)
      version.autoresizingMask = [.width, .minYMargin]
      restart.box(w - 277, h - 30, 168, 29)
      refresh.box(w - 104, h - 30, 104, 29)
      restart.autoresizingMask = [.minXMargin, .minYMargin]
      refresh.autoresizingMask = [.minXMargin, .minYMargin]
      nav.box(0, h - 67, w, 29)
      nav.autoresizingMask = [.width, .minYMargin]
      access.prepare()
      access.onReady = { [weak self] in
        guard let self, self.epoch == token else { return }
        self.ready = true
      }
      body.add(access.root)
      access.root.box(0, 0, w, h - 70)
      access.root.autoresizingMask = [.width, .height]
    } else if subpage == 1 {
      configuration()
    } else {
      audit(token)
    }
  }
  @objc func onSubpage(_ sender: NSSegmentedControl) {
    guard !access.busy else {
      sender.selectedSegment = subpage
      return
    }
    subpage = sender.selectedSegment
    display(3)
  }
  func restart() {
    guard !access.busy else {
      notice(L("access.saving"))
      return
    }
    guard let app = NSApp.delegate as? App,
      app.windows.allSatisfy({
        $0.workspaces.isEmpty && $0.chooser == nil && $0.embedded?.editor?.testing != true
          && !$0.transferring && $0.embedded?.busy != true && $0.embedded?.editor?.dirty != true
      }), app.pendingCloses == 0
    else {
      notice(L("ctx.restartDenied"))
      return
    }
    guard alert(L("profiles.relaunch"), L("profiles.relaunchHint"), confirm: L("profiles.relaunch"))
    else { return }
    RPC.send(["op": "stop"]) { [weak self] result in
      switch result {
      case .success: DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { self?.display(3) }
      case .failure(let e): notice(L("ui.request_failed"), e.localizedDescription)
      }
    }
  }
  func report(_ text: String, _ y: CGFloat, _ height: CGFloat) -> NSTextView {
    let field = NSTextView()
    field.isEditable = false
    field.isSelectable = true
    field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    field.textContainerInset = NSSize(width: 8, height: 6)
    let container = scrollPane(field, horizontal: false)
    container.box(29, y, 598, height)
    container.borderType = .bezelBorder
    field.frame = container.contentView.bounds
    field.autoresizingMask = [.width]
    field.string = text
    body.add(container)
    return field
  }
  func configuration() {
    let config = [
      "mcpServers": ["sqlpier": ["command": RPC.engine.path, "args": ["mcp"]] as Object]
    ]
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return }
    let text = String(decoding: data, as: UTF8.self)
    _ = report(text, 128, 179)
    note(L("settings.usage"), x: 29, y: 18, w: 370, h: 88)
    let copy = Button(L("settings.copy"), "doc.on.doc") {}
    copy.block = { [weak copy] in
      clipboard(text)
      copy?.title = L("settings.copied")
    }
    copy.style = .primary
    copy.box(405, 73, 222, 32)
    let example = Button(L("settings.copyExample"), "text.bubble") {}
    let prompt = L("settings.example")
    example.toolTip = prompt
    example.block = { [weak example] in
      clipboard(prompt)
      example?.title = L("settings.copiedExample")
    }
    example.box(405, 31, 222, 32)
    body.add(copy, example)
    ready = true
  }
  func audit(_ token: Int) {
    let live = report(L("ui.loading_2"), 202, 100)
    let recent = label(L("settings.recent"), 12, .semibold)
    recent.box(30, 170, 420, 20)
    body.add(recent)
    let field = report(L("ui.loading_2"), 21, 140)
    RPC.send(["op": "activity"]) { [weak self] res in
      guard let self, self.epoch == token else { return }
      do {
        let rows = try res.get() as? [Object] ?? []
        live.string =
          rows.isEmpty
          ? L("settings.no")
          : rows.map { r in
            let mark = r.flag("error") ? "×" : r.flag("done") ? "✓" : "…"
            return
              "\(mark)  \(r.str("client"))   \(r.str("action"))   \(r.num("age"))s   \(r.str("connection"))"
          }.joined(separator: "\n")
      } catch { live.string = error.localizedDescription }
    }
    RPC.send(["op": "audit"]) { [weak self] res in
      guard let self, self.epoch == token else { return }
      do {
        let rows = try res.get() as? [Object] ?? []
        field.string =
          rows.isEmpty
          ? L("settings.no")
          : rows.map { r in
            let time = Date(timeIntervalSince1970: Double(r.num("time"))).formatted(
              date: .abbreviated, time: .standard)
            return
              "\(time)   \(r.flag("ok") ? "✓":"×")   \(r.str("action"))   \(r.str("connection"))"
          }.joined(separator: "\n")
        self.ready = true
      } catch { field.string = error.localizedDescription }
    }
  }
}
