import AppKit

enum Preferences {
  static let storage = UserDefaults.standard
  static var hints: Bool { storage.object(forKey: "showHints") as? Bool ?? true }
  static var doubleShift: Bool {
    get { previewFolder != nil || (storage.object(forKey: "doubleShift") as? Bool ?? true) }
    set { if previewFolder == nil { storage.set(newValue, forKey: "doubleShift") } }
  }
  static var sample: Bool { storage.object(forKey: "openSample") as? Bool ?? false }
  static var numbers: Bool { editorLayout.numbers }
  static var menuBar: Bool { storage.object(forKey: "showStatusMenu") as? Bool ?? true }
  static var insertName: Bool { storage.bool(forKey: "insertObjectName") }
  static var prettyJSON: Bool { storage.object(forKey: "prettyJSON") as? Bool ?? true }
  static var timestampZone: TimeZone {
    let id = storage.string(forKey: "timestampZone") ?? "system"
    return id == "system" ? .autoupdatingCurrent : TimeZone(identifier: id) ?? .autoupdatingCurrent
  }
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
  private static var previewCountMode: TableCountMode = .smart
  static var countMode: TableCountMode {
    get {
      if previewFolder != nil { return previewCountMode }
      return storage.string(forKey: "tableCountMode").flatMap(TableCountMode.init(rawValue:)) ?? .smart
    }
    set {
      guard newValue != countMode else { return }
      if previewFolder == nil { storage.set(newValue.rawValue, forKey: "tableCountMode") }
      else { previewCountMode = newValue }
      for window in (NSApp.delegate as? App)?.windows ?? [] {
        for ws in window.workspaces { ws.counts.cancelIfStale() }
      }
    }
  }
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
        if let sheet = panel.controller as? Structure, sheet.page < 4 {
          sheet.grid.table.applyResultFont(minimum: sheet.page == 0 ? 32 : 26)
        }
        (panel.controller as? TableDesigner)?.grid.applyResultFont(minimum: 32)
      }
      for ws in w.workspaces {
        ws.applyTreeFont()
        for tab in ws.tabs { tab.applyPreferences() }
      }
    }
  }
}

extension NSTableView {
  func configureResultGrid() {
    style = .plain
    rowSizeStyle = .custom
    usesAutomaticRowHeights = false
    intercellSpacing = NSSize(width: 1, height: 1)
  }

  fileprivate func applyGridPreferences() {
    applyResultFont()
    usesAlternatingRowBackgroundColors = Preferences.striped
    gridStyleMask =
      Preferences.vertical
      ? [.solidHorizontalGridLineMask, .solidVerticalGridLineMask] : [.solidHorizontalGridLineMask]
  }
}

extension QueryPane {
  func applyPreferences() {
    editor.applyEditorLayout()
    detail.applyResultFont()
    fieldSheet?.applyFont()
    preview.table.applyGridPreferences()
    exportSheet?.preview.table.applyResultFont()
    editor.needsDisplay = true
    grid.applyGridPreferences()
    infoPane?.applyPreferences()
    marks.needsDisplay = true
    layoutRegions()
  }
}

/// The sample is fully visible in its document. Keep wheel and trackpad
/// scrolling on the settings page even when the pointer is over the grid.
private final class SettingsSampleScroll: NSScrollView {
  override func scrollWheel(with event: NSEvent) { enclosingScrollView?.scrollWheel(with: event) }
}

final class Settings: NSWindowController, NSWindowDelegate {
  let root = Panel(.windowBackgroundColor)
  private let side = Panel(Design.surface), pane = Panel(.windowBackgroundColor),
    body = Panel(.clear)
  private lazy var pageScroll = scrollPane(body, horizontal: false)
  private var minimumHeight: CGFloat = 0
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
  private(set) var restarting = false
  let access = MCPAccess()
  private var probe: Progress?
  private weak var configurationText: NSTextView?
  private weak var copyConfiguration: Button?
  var records: [Object] { access.records }
  var ready = false
  private var preview: PreviewGrid?
  private var choices = [ThemeChoice]()
  private(set) var previewScroll: NSScrollView?
  private var previewTop: CGFloat = 0
  private(set) var fontControls = [TextRole: FontControl]()
  private var fontSamples = [TextRole: NSTextField]()
  private weak var spacingPicker: NSPopUpButton?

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
    pageScroll.drawsBackground = false
    pageScroll.scrollerStyle = .overlay
    pane.add(heading, pageScroll)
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
    if let window, window.attachedSheet != nil {
      window.presentWithSheets()
      return
    }
    display(index)
    showWindow(nil)
    window?.presentWithSheets()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if !access.busy { probe?.cancel() }
    return !access.busy
  }

  func display(_ index: Int) {
    guard !access.busy, window?.attachedSheet == nil, sections.indices.contains(index) else { return }
    if page == 4 { keyboard.cancel() }
    probe?.cancel()
    probe = nil
    epoch += 1
    page = index
    ready = false
    for button in navigation {
      button.selected = button.tag == index
      button.setAccessibilityValue(button.selected ? 1 : 0)
    }
    heading.stringValue = L(sections[index])
    body.subviews.forEach { $0.removeFromSuperview() }
    minimumHeight = 0
    preview = nil
    previewScroll = nil
    fontControls.removeAll()
    fontSamples.removeAll()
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
    // The document uses AppKit's bottom-left origin. Keep its top anchored
    // when resizing, including when the sample's row height changes.
    let top = max(0, body.bounds.height - pageScroll.documentVisibleRect.maxY)
    pageScroll.box(padding, 14, pane.bounds.width - padding * 2, h - 72)
    if let table = preview?.table, table.numberOfRows > 0 {
      let rows = table.rect(ofRow: table.numberOfRows - 1).maxY
      minimumHeight = previewTop + (table.headerView?.frame.height ?? 0) + rows + 8
    }
    let size = pageScroll.contentSize
    body.box(0, 0, size.width, max(size.height, minimumHeight))
    let origin = NSPoint(x: 0, y: max(0, body.bounds.height - size.height - top))
    pageScroll.contentView.scroll(to: origin)
    pageScroll.reflectScrolledClipView(pageScroll.contentView)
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
      if let text = box.documentView as? Editor, !text.isHorizontallyResizable {
        text.frame.size.width = box.contentView.bounds.width
      }
      if let table = preview?.table {
        let available = box.contentSize.width
        var left: CGFloat = 0
        for (column, fraction) in zip(table.tableColumns, [0.14, 0.39, 0.61, 0.80, 1.0]) {
          let right = floor(available * fraction)
          column.width = right - left - table.intercellSpacing.width
          left = right
        }
      }
    }
  }
  private func section(_ title: String, top: CGFloat, action: NSButton? = nil) {
    let y = body.bounds.height - top - 20
    var width = body.bounds.width
    if let action {
      action.bezelStyle = .inline
      action.sizeToFit()
      action.frame.origin = NSPoint(x: width - action.frame.width, y: y)
      action.autoresizingMask = [.minXMargin, .minYMargin]
      body.add(action)
      width -= action.frame.width + SettingLayout.gap
    }
    let caption = label(L(title), 13, .semibold)
    caption.box(0, y, width, 20)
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
    control.changed = { [weak self] in self?.refreshFontSample(role) }
    fontControls[role] = control
    return control
  }

  private func refreshFontSample(_ role: TextRole) {
    guard let view = fontSamples[role] else { return }
    let center = view.frame.midY
    view.font = role.font
    if role == .sql {
      view.maximumNumberOfLines = 2
      view.attributedStringValue = NSAttributedString(string: L("fonts.sqlSample"), attributes: [
        .font: role.font, .foregroundColor: Design.accent,
        .paragraphStyle: Preferences.editorLayout.paragraph(font: role.font),
      ])
    }
    let height = min(role == .sql ? 82 : 42, ceil(view.intrinsicContentSize.height))
    view.frame.size.height = height
    view.frame.origin.y = center - height / 2
  }

  private func typography() {
    let end = group(top: 4) { card in
      for role in TextRole.allCases {
        card.row(role.label, fontControl(role), width: 340, height: 42)
        if role == .sql {
          let picker = option(EditorLayout.spacings.map { "\($0) pt" }, EditorLayout.spacings.map(String.init),
            "editor.spacing", String(Preferences.editorLayout.spacing))
          spacingPicker = picker
          card.row("fonts.spacing", picker, width: 82, height: 38)
        }
      }
    }
    section("settings.sample", top: end + 12)
    let samples = SettingGroup(width: body.bounds.width)
    for role in TextRole.allCases {
      let view = label("")
      switch role {
      case .sql: view.stringValue = L("fonts.sqlSample")
      case .result: view.stringValue = L("fonts.resultSample")
      case .browser: view.stringValue = L("fonts.browserSample")
      }
      view.font = role.font
      view.textColor = role == .sql ? Design.accent : Design.text
      view.toolTip = view.stringValue
      view.lineBreakMode = .byTruncatingTail
      samples.row(role.label, view, width: body.bounds.width - 163, height: role == .sql ? 86 : 43)
      fontSamples[role] = view
      refreshFontSample(role)
    }
    samples.frame.origin.y = body.bounds.height - end - 40 - samples.frame.height
    body.add(samples)
    let note = NSTextField(wrappingLabelWithString: L("fonts.caption"))
    note.font = .systemFont(ofSize: 12)
    note.textColor = .secondaryLabelColor
    note.box(3, samples.frame.minY - 47, body.bounds.width - 193, 36)
    note.autoresizingMask = [.width, .minYMargin]
    let reset = NSButton(title: L("fonts.reset"), target: self, action: #selector(resetFonts))
    reset.box(body.bounds.width - 180, samples.frame.minY - 46, 181, 34)
    reset.autoresizingMask = [.minXMargin, .minYMargin]
    body.add(note, reset)
    minimumHeight = body.bounds.height - note.frame.minY + 6
    ready = true
  }

  @objc func resetFonts() {
    Preferences.restoreFonts()
    spacingPicker?.selectItem(at: Preferences.editorLayout.spacing)
    for (role, control) in fontControls {
      control.synchronize()
      refreshFontSample(role)
    }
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
      let bottom = group(top: 191) { panel in
        let packs = Language.packs
        let selected = Preferences.storage.string(forKey: "language") ?? Language.chosen
        panel.row(
          "ui.language",
          option(
            [L("ui.system_default")] + packs.map(\.nativeName), ["system"] + packs.map(\.locale),
            "language", selected))
        panel.row("settings.demo", toggle("openSample", Preferences.sample), width: 40)
        panel.row(
          "settings.insertName", toggle("insertObjectName", Preferences.insertName), width: 40)
        panel.row(
          "status.visible", toggle("showStatusMenu", Preferences.menuBar), width: 40, height: 66,
          detail: L("status.visibleHelp"))
      }
      let footer = NSTextField(wrappingLabelWithString: L("settings.apply"))
      footer.font = .systemFont(ofSize: 12)
      footer.textColor = .secondaryLabelColor
      footer.box(3, body.bounds.height - bottom - 36, body.bounds.width - 8, 28)
      footer.autoresizingMask = [.width, .minYMargin]
      body.add(footer)
      minimumHeight = body.bounds.height - footer.frame.minY + 6
      #if SQLPIER_UPDATES || SQLPIER_LOCAL
        let updates = SoftwareUpdates.shared
        let top = minimumHeight + 16
        section("updates.title", top: top, action: updates.checkButton())
        minimumHeight = group(top: top + 32) { panel in
          if let reason = updates.unavailable {
            let field = label(reason.title, InterfaceType.body)
            field.alignment = .right
            field.textColor = .secondaryLabelColor
            field.toolTip = reason.detail
            panel.row("updates.status", field, width: body.bounds.width - 163)
            return
          }
          #if SQLPIER_UPDATES
            #if SQLPIER_LOCAL
              let detail: String? = L("updates.checkOnly")
            #else
              let detail: String? = nil
            #endif
            panel.row("updates.automatic", toggle("updates.automatic", updates.automatic),
              width: 40, height: detail == nil ? 46 : 70, detail: detail)
            panel.row("updates.beta", toggle("updates.beta", updates.includesBeta), width: 40)
            panel.row("updates.lastCheck", updates.lastCheckLabel(), width: body.bounds.width - 163)
          #endif
        } + 6
      #endif
    case 1:
      let layout = Preferences.editorLayout
      let end = group(top: 4) { card in
        let widthLabels = EditorLayout.tabWidths.map {
          $0 == 0 ? L("ui.system_default") : L("editor.tabSpaces", ["count": String($0)])
        }
        card.row("settings.tab", option(
          [L("settings.tabChar"), L("settings.twoSpaces"), L("settings.fourSpaces")],
          ["0", "2", "4"], "indent", String(Preferences.indent)), width: 166, height: 35)
        card.row("editor.tabWidth", option(widthLabels, EditorLayout.tabWidths.map(String.init),
          "editor.tabWidth", String(layout.tabWidth)), width: 166, height: 35)
        card.row("editor.wrap", toggle("editor.wrap", layout.wraps), width: 40, height: 32)
        card.row("settings.lines", toggle("showNumbers", layout.numbers), width: 40, height: 32)
        card.row("editor.highlightLine", toggle("editor.highlightLine", layout.highlightsLine), width: 40, height: 32)
        card.row("settings.tips", toggle("showHints", Preferences.hints), width: 40, height: 32)
        let automatic = toggle("editor.automatic", EditorOptions.current.automatic)
        automatic.action = #selector(changeEditorAssist(_:))
        card.row("editor.automatic", automatic, width: 40, height: 32)
        let input = NSButton(
          title: L("editor.configure"), target: self, action: #selector(showEditorPreferences))
        card.row("editor.input", input, width: 166, height: 36)
        let history = NSButton(
          title: L(QueryArchive.shared.enabled ? "history.enabled" : "history.disabled"),
          target: self, action: #selector(showQueryHistoryPreferences(_:)))
        card.row("history.preferences", history, width: 166, height: 36)
      }
      let reset = NSButton(title: L("editor.resetLayout"), target: self, action: #selector(resetEditorLayout))
      section("settings.sample", top: end + 9, action: reset)
      previewTop = end + 36
      minimumHeight = previewTop + 126
      let text = Editor()
      text.isRichText = false
      text.isEditable = false
      text.font = TextRole.sql.font
      text.backgroundColor = Design.canvas
      text.textColor = Design.text
      text.string = L("settings.sqlSample")
      text.textContainerInset.height = 6
      text.setAccessibilityLabel(L("settings.sample"))
      text.isVerticallyResizable = true
      let box = scrollPane(text, horizontal: false)
      box.borderType = .lineBorder
      previewScroll = box
      body.add(box)
      box.box(0, 6, body.bounds.width, body.bounds.height - previewTop - 6)
      text.frame.size = box.contentSize
      text.applyEditorLayout()
    default:
      previewGroup { card in
        let choiceWidth: CGFloat = 240
        card.row(
          "settings.height",
          option(
            [L("settings.tight"), L("settings.standard"), L("settings.air")], ["17", "21", "28"],
            "rowSize", String(Int(Preferences.rows))), width: choiceWidth)
        card.row("settings.grid", toggle("showGrid", Preferences.vertical), width: 40)
        card.row("settings.stripe", toggle("stripe", Preferences.striped), width: 40)
        card.row("settings.pretty", toggle("prettyJSON", Preferences.prettyJSON), width: 40)
        let modes = TableCountMode.allCases
        let counts = option(modes.map(\.title), modes.map(\.rawValue), "tableCountMode", Preferences.countMode.rawValue)
        counts.toolTip = L("counts.strategyHelp")
        card.row("counts.strategy", counts, width: choiceWidth)
        card.row("settings.timestampZone", timestampZonePicker(), width: choiceWidth)
        let region = toggle("ip.region", IPRegionSettings.current != nil)
        region.action = #selector(changeIPRegion(_:))
        region.toolTip = L("ip.help")
        card.row("ip.region", region, width: 40)
        let manage = NSButton(title: L("ip.manage"), target: self, action: #selector(manageIPRegion))
        manage.identifier = .init("ip.manage")
        card.row("ip.library", manage, width: 166)
      }
      let sample = PreviewGrid()
      sample.table.configureResultGrid()
      sample.table.allowsColumnResizing = false
      sample.table.allowsColumnReordering = false
      let box = SettingsSampleScroll()
      box.borderType = .lineBorder
      box.documentView = sample.table
      sample.boxView = box
      preview = sample
      sample.table.setAccessibilityLabel(L("settings.sample"))
      sample.table.applyGridPreferences()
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
      previewScroll = box
      body.add(box)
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
    for choice in choices {
      choice.state = choice === control ? .on : .off
      choice.setAccessibilityValue(choice === control ? 1 : 0)
      choice.needsDisplay = true
    }
  }

  private func timestampZonePicker() -> NSPopUpButton {
    let local = TimeZone.current
    let system = L("settings.systemZone") + " · " + CellTimestamp.offset(local.secondsFromGMT())
    let regions = TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" && $0 != "GMT" }.sorted()
    let values = ["system", "UTC"] + regions
    let control = option(
      [system, "UTC"] + regions, values, "timestampZone",
      Preferences.storage.string(forKey: "timestampZone") ?? "system")
    control.menu?.insertItem(.separator(), at: 2)
    control.toolTip = L("settings.timestampZoneHelp")
    return control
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
  @objc func resetEditorLayout() {
    var defaults = EditorLayout()
    defaults.spacing = Preferences.editorLayout.spacing
    Preferences.editorLayout = defaults
    display(1)
  }

  @objc func onOption(_ control: NSPopUpButton) {
    guard let key = control.identifier?.rawValue,
      let value = control.selectedItem?.representedObject as? String
    else { return }
    if key == "editor.spacing" {
      guard let spacing = Int(value), EditorLayout.spacings.contains(spacing) else { return }
      Preferences.editorLayout.spacing = spacing
      refreshFontSample(.sql)
      return
    }
    if key == "editor.tabWidth" {
      guard let width = Int(value), EditorLayout.tabWidths.contains(width) else { return }
      Preferences.editorLayout.tabWidth = width
      (previewScroll?.documentView as? Editor)?.applyEditorLayout()
      return
    }
    if key == "rowSize", let size = Int(value) {
      Preferences.chooseRows(size)
      preview?.table.applyGridPreferences()
      layout()
      return
    }
    if key == "tableCountMode", let mode = TableCountMode(rawValue: value) {
      Preferences.countMode = mode
      return
    }
    guard previewFolder == nil else { return }
    if key == "indent" {
      Preferences.storage.set(Int(value), forKey: key)
    } else {
      Preferences.storage.set(value, forKey: key)
    }
  }
  @objc func onToggle(_ control: NSSwitch) {
    guard let key = control.identifier?.rawValue else { return }
    if key == "showStatusMenu", let menu = (NSApp.delegate as? App)?.statusMenu {
      menu.install(control.state == .on)
      control.state = menu.enabled ? .on : .off
    }
    let enabled = control.state == .on
    switch key {
    #if SQLPIER_UPDATES
      case "updates.automatic": SoftwareUpdates.shared.automatic = enabled
      case "updates.beta": SoftwareUpdates.shared.includesBeta = enabled
    #endif
    case "editor.wrap": Preferences.editorLayout.wraps = enabled
    case "showNumbers": Preferences.editorLayout.numbers = enabled
    case "editor.highlightLine": Preferences.editorLayout.highlightsLine = enabled
    default:
      if previewFolder == nil { Preferences.storage.set(enabled, forKey: key) }
    }
    switch key {
    case "editor.wrap", "showNumbers", "editor.highlightLine":
      (previewScroll?.documentView as? Editor)?.applyEditorLayout()
    case "showHints": Preferences.refresh()
    case "showGrid", "stripe":
      Preferences.refresh()
      preview?.table.applyGridPreferences()
    default: break
    }
  }
  private func mcp() {
    let token = epoch
    let w = body.bounds.width, h = body.bounds.height
    let version = label(L("settings.service"), InterfaceType.panelTitle, .semibold)
    let refresh = Button(L("ui.refresh"), "arrow.clockwise") { [weak self] in self?.display(3) }
    let restart = Button(L("profiles.relaunch")) { [weak self] in self?.restart() }
    restart.isEnabled = false
    refresh.box(w - 104, h - 30, 104, 29)
    restart.box(refresh.frame.minX - DialogActions.gap - 168, h - 30, 168, 29)
    version.box(2, h - 27, restart.frame.minX - 12, 23)
    version.autoresizingMask = [.width, .minYMargin]
    restart.autoresizingMask = [.minXMargin, .minYMargin]
    refresh.autoresizingMask = [.minXMargin, .minYMargin]
    let nav = NSSegmentedControl(
      labels: [L("settings.scope"), L("settings.access"), L("settings.task")],
      trackingMode: .selectOne, target: self, action: #selector(onSubpage(_:)))
    nav.selectedSegment = subpage
    nav.segmentDistribution = .fillEqually
    nav.setAccessibilityLabel(L("settings.mcp"))
    nav.box(0, h - 67, w, 29)
    nav.autoresizingMask = [.width, .minYMargin]
    let content = subpage == 0 ? access.root : Panel(.clear)
    content.box(0, 0, w, nav.frame.minY - 3)
    content.autoresizingMask = [.width, .height]
    body.add(version, restart, refresh, nav, content)

    if subpage == 0 {
      access.prepare()
      access.onReady = { [weak self] in
        guard let self, self.epoch == token else { return }
        self.ready = true
      }
    }
    let showStatus = subpage == 1 ? configuration(in: content) : nil
    let pending = subpage == 2 ? NSTextField(wrappingLabelWithString: L("ui.loading_2")) : nil
    if let pending {
      pending.font = InterfaceType.actionFont
      pending.textColor = .secondaryLabelColor
      pending.box(0, content.bounds.height - 62, w, 54)
      pending.autoresizingMask = [.width, .minYMargin]
      content.add(pending)
    }
    access.sender(["op": "status"]) { [weak self, weak version, weak restart, weak content, weak pending] response in
      guard let self, self.epoch == token, let content else { return }
      let state = (try? response.get()) as? Object
      guard let r = state, r.strictFlag("running") == true,
        let release = MCPProbe.Components.version(r.str("version")), let pid = r.strictInt("pid")
      else {
        let offline = state?.strictFlag("running") == false
        let message = L(offline ? "mcpTest.offline" : "status.unavailable")
        version?.stringValue = L(offline ? "status.off" : "status.unavailable")
        version?.toolTip = message
        version?.textColor = Design.muted
        showStatus?(.init(), message)
        if self.subpage == 0 { self.access.unavailable(message) }
        pending?.stringValue = message
        self.ready = true
        return
      }
      let owned = MCPProbe.owned(r)
      restart?.isEnabled = owned == true && !self.restarting
      if owned == false { restart?.showTip(L("status.externalHelp")) }
      let origin = L(owned == true ? "settings.active" : owned == false ? "status.external" : "settings.service")
      version?.stringValue = "●  " + origin
        + " · SQLPier \(release) · PID \(pid)"
      version?.textColor = Design.positive
      version?.toolTip = owned == false ? L("status.externalHelp") : version?.stringValue
      let issue = MCPProbe.upgradeHint(r, owned: owned)
      if let issue {
        version?.stringValue = origin + " · " + L("perf.legacyBadge")
        version?.textColor = Design.text
        version?.toolTip = issue
      }
      showStatus?(.init(helper: r["mcpHelper"] as? Object, service: r),
        issue ?? MCPProbe.accessHint(shared: r.strictInt("sharedCount"), locked: r.strictInt("lockedSharedCount")))
      switch self.subpage {
      case 0:
        if let issue {
          self.access.unavailable(issue)
          self.ready = true
        } else {
          self.access.load()
        }
      case 2:
        pending?.removeFromSuperview()
        self.audit(in: content, token: token)
      default: self.ready = true
      }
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
    guard !restarting else { return }
    guard !access.busy else {
      notice(L("access.saving"))
      return
    }
    guard let app = NSApp.delegate as? App, !app.terminating,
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
    restarting = true
    DesktopService.shared.stop(app.desktopLeases, restarting: true) { [weak self] result in
      self?.restarting = false
      if case .success(.stopped) = result { app.desktopLeases = DesktopLeases() }
      guard !app.terminating else { return }
      if self?.page == 3 { self?.display(3) }
      if case .failure(let e) = result { notice(L("ui.request_failed"), e.localizedDescription) }
    }
  }
  private func report(_ title: String) -> (scroll: NSScrollView, text: NSTextView) {
    let field = NSTextView()
    field.isEditable = false
    field.isSelectable = true
    field.isRichText = false
    field.font = .monospacedSystemFont(ofSize: InterfaceType.body, weight: .regular)
    field.textContainerInset = NSSize(width: 8, height: 6)
    field.textContainer?.widthTracksTextView = true
    field.isVerticallyResizable = true
    field.autoresizingMask = [.width]
    field.setAccessibilityLabel(title)
    let scroll = scrollPane(field, horizontal: false)
    scroll.borderType = .bezelBorder
    return (scroll, field)
  }

  private func configuration(in content: Panel) -> (MCPProbe.Components, String?) -> Void {
    let w = content.bounds.width, h = content.bounds.height
    let actionWidth: CGFloat = 213
    let actionsX = w - actionWidth
    let mode = NSSegmentedControl(
      labels: ["JSON", L("mcpTest.entry"), L("mcpTest.command")],
      trackingMode: .selectOne, target: self, action: #selector(changeConfiguration(_:)))
    mode.segmentDistribution = .fillEqually
    mode.box(0, h - 37, 294, 28)
    mode.autoresizingMask = [.minYMargin]
    mode.selectedSegment = 0
    mode.setAccessibilityLabel(L("settings.access"))
    let preview = report(L("settings.access"))
    preview.scroll.box(0, 136, w, h - 184)
    preview.scroll.autoresizingMask = [.width, .height]
    preview.text.string = MCPConfiguration.json.text(for: RPC.engine)
    configurationText = preview.text
    let copy = Button(L("settings.copy"), "doc.on.doc") {}
    copyConfiguration = copy
    copy.block = { [weak self, weak copy] in
      guard let value = self?.configurationText?.string, !value.isEmpty else { return }
      clipboard(value)
      copy?.title = L("settings.copied")
    }
    copy.style = .primary
    copy.box(actionsX, h - 38, actionWidth, 30)
    copy.autoresizingMask = [.minXMargin, .minYMargin]
    let example = Button(L("settings.copyExample"), "text.bubble") {}
    let prompt = L("settings.example")
    example.toolTip = prompt
    example.block = { [weak example] in
      clipboard(prompt)
      example?.title = L("settings.copiedExample")
    }
    example.box(actionsX, 48, actionWidth, 30)
    example.autoresizingMask = [.minXMargin]
    let identity = NSTextField(wrappingLabelWithString: MCPProbe.Components().label)
    identity.identifier = .init("mcp.components")
    identity.font = .systemFont(ofSize: InterfaceType.body)
    identity.box(0, 84, w, 42)
    identity.autoresizingMask = [.width]
    let result = NSTextField(wrappingLabelWithString: L("settings.usage"))
    result.identifier = .init("mcp.diagnosis")
    result.textColor = Design.muted
    result.font = .systemFont(ofSize: InterfaceType.body)
    result.box(0, 2, actionsX - 12, 76)
    result.autoresizingMask = [.width]
    let check = Button(L("mcpTest.startCheck"), "checkmark.circle") {}
    check.box(actionsX, 8, actionWidth, 30)
    check.autoresizingMask = [.minXMargin]
    check.showTip(L("mcpTest.help"))
    check.isEnabled = false
    check.block = { [weak self, weak result, weak check, weak identity] in
      guard let self, let check, let result else { return }
      if let task = self.probe {
        task.cancel()
        return
      }
      let token = Progress(totalUnitCount: -1)
      self.probe = token
      let previous = (result.stringValue, result.textColor)
      check.title = L("ui.cancel")
      result.textColor = Design.muted
      result.stringValue = L("mcpTest.running")
      result.toolTip = nil
      DispatchQueue.global(qos: .userInitiated).async { [weak self, weak result, weak check] in
        let outcome = Result { try MCPProbe.run(progress: token) }
        DispatchQueue.main.async { [weak self, weak result, weak check] in
          guard let self, self.probe === token, let result, let check else { return }
          self.probe = nil
          check.title = L("mcpTest.startCheck")
          defer { result.toolTip = result.stringValue }
          if token.isCancelled {
            (result.stringValue, result.textColor) = previous
            return
          }
          do {
            let status = try outcome.get()
            identity?.stringValue = status.components.label
            identity?.toolTip = identity?.stringValue
            result.stringValue = status.guidance
            result.textColor = status.ready > 0 ? Design.positive : Design.text
          } catch {
            result.stringValue = (error as? PierError)?.localizedDescription ?? L("mcpTest.protocol")
            result.textColor = .systemRed
          }
        }
      }
    }
    content.add(mode, copy, preview.scroll, identity, result, example, check)
    return { [weak identity, weak result, weak check] components, hint in
      guard let identity, let result else { return }
      check?.isEnabled = true
      identity.stringValue = components.label
      identity.toolTip = identity.stringValue
      if let hint { result.stringValue = hint }
      result.toolTip = result.stringValue
    }
  }

  @objc private func changeConfiguration(_ sender: NSSegmentedControl) {
    guard let mode = MCPConfiguration(rawValue: sender.selectedSegment) else { return }
    configurationText?.string = mode.text(for: RPC.engine)
    copyConfiguration?.title = L("settings.copy")
  }
  private func audit(in content: Panel, token: Int) {
    let tasks = label(L("settings.tasks"), InterfaceType.body, .semibold)
    let history = label(L("settings.audit"), InterfaceType.body, .semibold)
    let live = report(tasks.stringValue), log = report(history.stringValue)
    content.add(tasks, live.scroll, history, log.scroll)
    content.onResize = { [weak content] in
      guard let size = content?.bounds.size else { return }
      let gap: CGFloat = 12
      let header: CGFloat = 28
      let top = size.height - 8
      let height = floor((top - 2 * header - gap) / 2)
      let middle = top - header - height - gap
      tasks.box(0, top - 20, size.width, 20)
      live.scroll.box(0, middle + gap, size.width, height)
      history.box(0, middle - 20, size.width, 20)
      log.scroll.box(0, 0, size.width, middle - header)
    }
    content.onResize?()
    window?.recalculateKeyViewLoop()

    // Both requests complete on the main thread, in either order.
    var remaining = 2
    func load(_ op: String, into field: NSTextView, empty: String, line: @escaping (Object) -> String) {
      field.string = L("ui.loading_2")
      field.textColor = .secondaryLabelColor
      access.sender(["op": op]) { [weak self, weak field] reply in
        guard let self, self.epoch == token, let field else { return }
        do {
          guard let rows = try reply.get() as? [Object] else { throw PierError(L("ui.invalid_result")) }
          field.string = rows.isEmpty ? empty : rows.map(line).joined(separator: "\n")
          field.textColor = rows.isEmpty ? .secondaryLabelColor : .textColor
        } catch {
          field.string = error.localizedDescription
          field.textColor = .systemRed
        }
        remaining -= 1
        self.ready = remaining == 0
      }
    }
    load("activity", into: live.text, empty: L("settings.noTasks")) { row in
      let mark = row.flag("error") ? "×" : row.flag("done") ? "✓" : "…"
      return "\(mark)  \(row.str("client"))   \(row.str("action"))   \(row.num("age"))s   \(row.str("connection"))"
    }
    load("audit", into: log.text, empty: L("settings.noAudit")) { row in
      let time = Date(timeIntervalSince1970: Double(row.num("time"))).formatted(date: .abbreviated, time: .standard)
      return "\(time)   \(row.flag("ok") ? "✓" : "×")   \(row.str("action"))   \(row.str("connection"))"
    }
  }
}
