import AppKit

enum ToolbarGeometry {
  static let button: CGFloat = 28
  static let icon: CGFloat = 18
  static let localIcon: CGFloat = 14
  static let navigationIcon: CGFloat = 12
  static let pickerMinimum: CGFloat = 116
  static let pickerHeight = Design.size("input", "height", 24)

  /// Match the side panel when space permits. Shrink the database picker
  /// before AppKit moves query actions into its overflow menu.
  static func pickerWidth(
    sidebar: CGFloat, window: CGFloat, otherItems: CGFloat, labels: Bool
  ) -> CGFloat {
    let aligned = floor(sidebar) - (labels ? 84 : 58)
    let available = floor(window - otherItems - 44)
    return max(pickerMinimum, min(330, aligned, available))
  }
}

extension MainWindow: NSToolbarDelegate, NSToolbarItemValidation {
  struct Tool {
    let key: String
    let symbol: String
    let labelKey: String
    let run: (MainWindow) -> Void
    init(_ key: String, _ symbol: String, label: String? = nil, _ run: @escaping (MainWindow) -> Void) {
      self.key = key
      self.symbol = symbol
      self.labelKey = label ?? key
      self.run = run
    }
  }
  static let actions: [Tool] = [
    Tool("ui.connect", "powerplug") { $0.connections() },
    Tool("ui.new_query", "square.and.pencil") { $0.active?.newTab() },
    Tool("ui.database", "cylinder.split.1x2") { _ in },
    Tool("ui.run", "play.fill") { $0.tab?.run() },
    Tool("ui.run_all", "forward.end.fill") { $0.tab?.run(all: true) },
    Tool("ui.stop", "stop.fill") { $0.stopActive() },
    Tool("ui.refresh", "arrow.clockwise") { $0.active?.refresh() },
    Tool("ui.columns", "list.bullet.rectangle") { $0.active?.showStructure() },
    Tool("classic.table_data", "tablecells") { $0.active?.browseSelection() },
    Tool("ui.explain", "chart.bar") { $0.tab?.run(explain: true) },
    Tool("ui.format", "text.alignleft") { $0.formatSQL() },
    Tool("ui.history", "clock.arrow.circlepath") { $0.tab?.pickHistory() },
    Tool("ui.compare", "rectangle.split.2x1") { $0.splitCompare() },
    Tool("ui.tools", "ellipsis.circle") { $0.actions() },
    Tool("ui.open_sql", "folder", label: "ui.open") { $0.openSQL() },
    Tool("ui.save_sql", "square.and.arrow.down", label: "ui.save") { $0.saveCurrentPage() },
    Tool("ui.import_csv", "tray.and.arrow.down", label: "transfer.add") { $0.importCSV() },
    Tool("ui.export_results", "tray.and.arrow.up", label: "toolbar.export") { $0.tab?.exportRows() },
    Tool("ui.query_favorites", "star", label: "library.favorites") { $0.favorites() },
    Tool("classic.begin", "play.square", label: "toolbar.begin") {
      $0.transaction($0.active?.profile.lite == true ? "BEGIN" : "START TRANSACTION")
    },
    Tool("classic.commit", "checkmark.circle", label: "transaction.commit") { $0.transaction("COMMIT") },
    Tool("classic.rollback", "arrow.uturn.backward.circle", label: "transaction.rollback") { $0.transaction("ROLLBACK") },
    Tool("structure.copy", "doc.on.doc", label: "toolbar.copyDDL") { $0.active?.copyDefinition() },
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
    toolbarDB.frame.size = NSSize(width: pickerWidth.constant, height: ToolbarGeometry.pickerHeight)
    pickerWidth.priority = .defaultHigh
    pickerWidth.isActive = true
    toolbarDB.widthAnchor.constraint(greaterThanOrEqualToConstant: ToolbarGeometry.pickerMinimum)
      .isActive = true
    toolbarDB.heightAnchor.constraint(equalToConstant: ToolbarGeometry.pickerHeight).isActive = true
    window?.toolbarStyle = .expanded
  }
  func fitDatabasePicker(sidebar: CGFloat) {
    guard let window, sidebar > 0 else { return }
    let labels = nativeBar.displayMode != .iconOnly
    var occupied: CGFloat = 0
    for item in nativeBar.items {
      if item.itemIdentifier == .space {
        occupied += 20
      } else if let tool = item as? ToolItem, tool.itemIdentifier.rawValue != "ui.database" {
        occupied += (labels ? tool.labeledWidth : ToolbarGeometry.button) + DialogActions.gap
      }
    }
    let width = ToolbarGeometry.pickerWidth(
      sidebar: sidebar, window: window.contentLayoutRect.width, otherItems: occupied, labels: labels)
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
    item.label = L(action.labelKey)
    item.paletteLabel = action.key == action.labelKey ? item.label : L(action.key)
    // 首次绑定和改键都由 ShortcutHints 同步到已安装的按钮。
    defer {
      Shortcuts.shared.hints.watch(item)
      if item.view is ToolButton { item.validate() }
    }
    item.labeledWidth = max(
      ToolbarGeometry.button,
      ceil((item.label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width) + 8)
    if action.key == "ui.database" && flag {
      item.view = toolbarDB
      item.visibilityPriority = .high
      return item
    }
    let icon =
      ToolbarIcon.image(for: action.key)
      ?? NSImage(systemSymbolName: action.symbol, accessibilityDescription: item.paletteLabel)?
      .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
    if ["ui.run", "ui.stop", "ui.connect", "ui.new_query"].contains(action.key) {
      item.visibilityPriority = .high
    } else if ["ui.compare", "ui.explain", "ui.format"].contains(action.key) {
      item.visibilityPriority = .low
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
      button.setAccessibilityIdentifier(action.key)
      let side = ToolbarGeometry.button
      button.iconBox(0, 0)
      button.widthAnchor.constraint(equalToConstant: side).isActive = true
      button.heightAnchor.constraint(equalToConstant: side).isActive = true
      item.view = button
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
    let key = item.itemIdentifier.rawValue
    return permits(key == "ui.history" ? "ui.query_history" : key)
  }
}
