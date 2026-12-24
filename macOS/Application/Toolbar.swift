import AppKit

extension MainWindow: NSToolbarDelegate, NSToolbarItemValidation {
  struct Tool {
    let key: String
    let symbol: String
    let run: (MainWindow) -> Void
    init(_ key: String, _ symbol: String, _ run: @escaping (MainWindow) -> Void) {
      self.key = key
      self.symbol = symbol
      self.run = run
    }
  }
  static let actions: [Tool] = [
    Tool("ui.connect", "powerplug") { $0.connections() },
    Tool("ui.new_query", "square.and.pencil") { $0.active?.newTab() },
    Tool("ui.database", "cylinder.split.1x2") { _ in },
    Tool("ui.run", "play.fill") { $0.tab?.run() },
    Tool("ui.run_all", "forward.end.fill") { $0.tab?.run(all: true) },
    Tool("ui.stop", "stop.fill") { $0.tab?.stop() },
    Tool("ui.refresh", "arrow.clockwise") { $0.active?.refresh() },
    Tool("ui.columns", "list.bullet.rectangle") { $0.active?.showStructure() },
    Tool("classic.table_data", "tablecells") { $0.active?.browseSelection() },
    Tool("ui.explain", "chart.bar") { $0.tab?.run(explain: true) },
    Tool("ui.format", "text.alignleft") { $0.formatSQL() },
    Tool("ui.history", "clock.arrow.circlepath") { $0.tab?.pickHistory() },
    Tool("ui.compare", "rectangle.split.2x1") { $0.splitCompare() },
    Tool("ui.tools", "ellipsis.circle") { $0.actions() },
    Tool("ui.open_sql", "folder") { $0.openSQL() },
    Tool("ui.save_sql", "square.and.arrow.down") { $0.saveSQL() },
    Tool("ui.import_csv", "tray.and.arrow.down") { $0.importCSV() },
    Tool("ui.export_results", "tray.and.arrow.up") { $0.tab?.exportRows() },
    Tool("ui.query_favorites", "star") { $0.favorites() },
    Tool("classic.begin", "play.square") {
      $0.transaction($0.active?.profile.lite == true ? "BEGIN" : "START TRANSACTION")
    },
    Tool("classic.commit", "checkmark.circle") { $0.transaction("COMMIT") },
    Tool("classic.rollback", "arrow.uturn.backward.circle") { $0.transaction("ROLLBACK") },
    Tool("structure.copy", "doc.on.doc") { $0.active?.copyDefinition() },
  ]
  func buildToolbar() {
    nativeBar.delegate = self
    nativeBar.allowsUserCustomization = true
    nativeBar.displayMode = .iconOnly
    nativeBar.autosavesConfiguration = previewFolder == nil
    // Let AppKit restore the display mode along with the user's item order.
    if #available(macOS 15.0, *) {
      nativeBar.allowsDisplayModeCustomization = true
    }
    toolbarDB.frame.size = NSSize(width: pickerWidth.constant, height: 24)
    pickerWidth.isActive = true
    toolbarDB.heightAnchor.constraint(equalToConstant: 24).isActive = true
    window?.toolbarStyle = .expanded
  }
  func fitDatabasePicker(sidebar: CGFloat) {
    let inset: CGFloat = nativeBar.displayMode == .iconAndLabel ? 84 : 58
    let width = min(330, max(116, floor(sidebar) - inset))
    if pickerWidth.constant != width { pickerWidth.constant = width }
  }
  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    Self.actions.map { NSToolbarItem.Identifier($0.key) } + [.space, .flexibleSpace]
  }
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    let items = toolbarAllowedItemIdentifiers(toolbar)
    return [
      items[0], items[2], .space, items[1], items[3], items[4], items[5], .space,
      items[6], items[7], items[8], .space, items[9], items[10], .flexibleSpace,
      items[11], items[12], items[13],
    ]
  }
  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    guard let action = Self.actions.first(where: { $0.key == id.rawValue }) else { return nil }
    let item = ToolItem(itemIdentifier: id)
    item.owner = self
    item.label = L(action.key)
    item.paletteLabel = item.label
    item.toolTip = item.label
    if action.key == "ui.database" && flag {
      item.view = toolbarDB
      item.visibilityPriority = .high
      return item
    }
    let icon =
      ToolbarIcon.image(for: action.key)
      ?? NSImage(systemSymbolName: action.symbol, accessibilityDescription: item.label)?
      .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
    if action.key == "ui.run" { item.toolTip = Shortcuts.shared.tips }
    if ["ui.run", "ui.stop", "ui.connect"].contains(action.key) {
      item.visibilityPriority = .high
    }
    item.target = self
    item.action = #selector(invokeTool(_:))
    if flag, let icon {
      let button = ToolButton(image: icon, target: item, action: #selector(ToolItem.performTool))
      button.title = ""
      button.bezelStyle = .accessoryBarAction
      button.isBordered = false
      button.imageScaling = .scaleNone
      button.imagePosition = .imageOnly
      button.toolTip = item.toolTip
      button.setAccessibilityLabel(item.label)
      button.contentTintColor = Design.glyph
      button.box(0, 0, 28, 28)
      button.widthAnchor.constraint(equalToConstant: 28).isActive = true
      button.heightAnchor.constraint(equalToConstant: 28).isActive = true
      item.view = button
      item.validate()
    } else {
      item.image = icon
    }
    return item
  }
  @objc func invokeTool(_ item: NSToolbarItem) {
    guard validateToolbarItem(item),
      let action = Self.actions.first(where: { $0.key == item.itemIdentifier.rawValue })
    else { return }
    action.run(self)
  }
  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    switch item.itemIdentifier.rawValue {
    case "ui.connect": return true
    case "ui.stop": return tab?.canStop == true
    case "ui.explain", "ui.run", "ui.run_all": return tab?.canRunEditor == true
    case "classic.begin", "classic.commit", "classic.rollback":
      return tab?.running == false && tab?.sessionLost == false && tab?.closedSession == false
        && tab?.missingReceipt == false && active?.profile.flag("readonly") == false
    case "ui.export_results": return tab?.canUseGrid == true
    case "classic.table_data": return active?.canBrowseSelection == true
    case "ui.columns", "structure.copy": return active?.shape != nil
    case "ui.compare": return workspaces.count >= 2
    default: return active != nil
    }
  }
}
