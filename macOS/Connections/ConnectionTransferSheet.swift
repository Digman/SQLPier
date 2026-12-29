import AppKit

private final class TransferTable: NSTableView {
  var toggle: ((Int) -> Void)?
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 49 && selectedRow >= 0 {
      toggle?(selectedRow)
    } else {
      super.keyDown(with: event)
    }
  }
}

private final class TransferCell: NSTableCellView {
  let boxButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let titleLabel = label("", InterfaceType.body, .medium)
  let address = label("", InterfaceType.caption)
  let database = label("")
  let folder = label("")
  let stateLabel = label("", InterfaceType.caption, .medium)
  override init(frame: NSRect) {
    super.init(frame: frame)
    add(boxButton, titleLabel, address, database, folder, stateLabel)
    for v in [titleLabel, address, database, folder, stateLabel] {
      v.lineBreakMode = .byTruncatingTail
      v.maximumNumberOfLines = 1
    }
    address.textColor = Design.muted
    folder.textColor = Design.muted
    address.lineBreakMode = .byTruncatingMiddle
    stateLabel.alignment = .right
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    let w = bounds.width
    let mid = floor(bounds.midY)
    let first = floor(w * 0.43)
    let second = floor(w * 0.64)
    boxButton.box(3, mid - 10, 22, 20)
    titleLabel.box(32, mid + 1, first - 43, 16)
    address.box(32, mid - 16, first - 43, 15)
    database.box(first, mid - 9, second - first - 10, 18)
    folder.box(second, mid - 9, w - second - 102, 18)
    stateLabel.box(w - 95, mid - 9, 85, 18)
  }
}

final class ConnectionTransferSheet: NSObject, NSWindowDelegate, NSTableViewDelegate,
  NSTableViewDataSource,
  NSSearchFieldDelegate
{
  private weak var owner: MainWindow?
  private let source: ConnectionSource
  private let preview: Object
  private let exporting: Bool
  private var selection: TransferSelection
  private let localMatches: [Int: AceCredential]?
  private var matches = [Int: AceCredential]()
  private var copied = Set<Int>()
  private var original: URL?
  private var working = false
  private var finished = false
  private var verified = false
  private(set) var firstImported: String?
  let panel = NSPanel(
    contentRect: .init(x: 0, y: 0, width: 746, height: 504),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  private let root = Panel(Design.canvas)
  private let header = label("", InterfaceType.panelTitle, .semibold)
  private let detail = label("", InterfaceType.body)
  private let search = NSSearchField()
  private let folderList = NSPopUpButton()
  private let select = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private let nameLabel = label(L("transfer.endpoint"), InterfaceType.caption, .medium)
  private let dbLabel = label(L("transfer.database"), InterfaceType.caption, .medium)
  private let folderLabel = label(L("transfer.folder"), InterfaceType.caption, .medium)
  private let kindLabel = label(L("transfer.type"), InterfaceType.caption, .medium)
  private let columns = Panel(Design.surface)
  private let table = TransferTable()
  private lazy var scroll = scrollPane(table, horizontal: false)
  private let nothing = label(L("ui.empty_search"), InterfaceType.body)
  private let updateExisting = NSButton(
    checkboxWithTitle: L("transfer.updateOption"), target: nil, action: nil)
  private let credentials = NSButton(
    checkboxWithTitle: L("transfer.keychain"), target: nil, action: nil)
  private let note = label("", InterfaceType.caption)
  private let summary = label("", InterfaceType.body, .medium)
  private let divider = Panel(Design.rule)
  private let submit = NSButton(title: "", target: nil, action: nil)
  private let cancel = NSButton(title: L("ui.cancel"), target: nil, action: nil)
  private lazy var invert = Button(L("transfer.invert"), "arrow.left.arrow.right") { [weak self] in
    self?.selection.invert()
    self?.redraw()
  }
  private lazy var skipped = Button("", "exclamationmark.triangle") { [weak self] in
    self?.showSkipped()
  }

  init(owner: MainWindow, source: ConnectionSource, preview: Object, exporting: Bool) throws {
    guard let rows = preview["rows"] as? [Object], let wire = preview["layout"] as? Object,
      rows.enumerated().allSatisfy({ $0.element.num("index") == $0.offset }),
      !rows.isEmpty || preview.num("folderCount") > 0 || !source.skipped.isEmpty
    else { throw PierError(L(source.isInstalledAce ? "transfer.emptyAce" : "transfer.empty")) }
    self.owner = owner
    self.source = source
    self.localMatches = source.isInstalledAce ? source.matchedCredentials(from: source) : nil
    self.exporting = exporting
    self.preview = preview
    selection = try TransferSelection(
      rows, layout: FavoriteFolders.decode(wire, collapsed: []), exporting: exporting,
      ace: source.isAce, allowUpdates: preview.flag("profileUpdates"))
    super.init()
    panel.delegate = self
    panel.isReleasedWhenClosed = false
    panel.title = L(exporting ? "transfer.exportTitle" : "transfer.importTitle")
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.styleMask.insert(.fullSizeContentView)
    panel.contentMinSize = .init(width: 660, height: 432)
    panel.contentView = root
    root.add(
      header, detail, search, folderList, columns, scroll, nothing, credentials, updateExisting, note, summary,
      divider, submit, cancel, invert, skipped)
    header.stringValue = panel.title
    detail.textColor = Design.muted
    detail.lineBreakMode = .byTruncatingMiddle
    let dup = rows.filter { $0.flag("duplicate") }.count
    let description = L(
      "transfer.counts",
      [
        "source": source.title, "rows": String(rows.count),
        "groups": String(preview.num("folderCount")),
      ])
    let duplicateNote =
      source.isAce && dup == rows.count
      ? L("transfer.allExisting")
      : L(source.isAce ? "transfer.duplicateCount" : "transfer.duplicates", ["n": String(dup)])
    detail.stringValue = description + (!exporting && dup > 0 ? " · " + duplicateNote : "")
    detail.toolTip = detail.stringValue
    skipped.isHidden = source.skipped.isEmpty
    skipped.title = L("transfer.skipped", ["n": String(source.skipped.count)])
    skipped.contentTintColor = .systemOrange
    skipped.setAccessibilityLabel(skipped.title)
    search.placeholderString = L("transfer.search")
    search.setAccessibilityLabel(search.placeholderString)
    search.delegate = self
    folderList.addItem(withTitle: L("transfer.allFolders"))
    for path in selection.groups {
      folderList.menu?.addItem(
        withTitle: path.joined(separator: "  /  "), action: nil, keyEquivalent: "")
    }
    folderList.target = self
    folderList.action = #selector(filter)
    folderList.isEnabled = !selection.groups.isEmpty
    folderList.setAccessibilityLabel(L("transfer.folder"))
    columns.add(select, nameLabel, dbLabel, folderLabel, kindLabel)
    for l in [nameLabel, dbLabel, folderLabel, kindLabel] { l.textColor = Design.muted }
    kindLabel.alignment = .right
    columns.edges = .minYEdge
    select.target = self
    select.action = #selector(selectVisible)
    select.allowsMixedState = true
    select.setAccessibilityLabel(L("transfer.selectVisible"))
    select.toolTip = L("transfer.selectVisible")
    table.headerView = nil
    table.backgroundColor = .clear
    table.style = .plain
    table.selectionHighlightStyle = .regular
    table.rowHeight = 43
    table.intercellSpacing = .zero
    table.usesAlternatingRowBackgroundColors = true
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    let col = NSTableColumn(identifier: .init("summary"))
    col.resizingMask = .autoresizingMask
    table.addTableColumn(col)
    table.delegate = self
    table.dataSource = self
    table.target = self
    table.doubleAction = #selector(doubleClicked)
    table.toggle = { [weak self] row in self?.toggle(row) }
    table.setAccessibilityLabel(panel.title)
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    nothing.alignment = .center
    nothing.textColor = Design.muted
    updateExisting.isHidden = selection.editable.isEmpty
    updateExisting.target = self
    updateExisting.action = #selector(toggleUpdates)
    updateExisting.font = InterfaceType.actionFont
    updateExisting.toolTip = L("transfer.updateNote")
    if source.isAce || !updateExisting.isHidden { kindLabel.stringValue = L("transfer.status") }
    credentials.isHidden = exporting || !source.isAce || rows.isEmpty
    credentials.target = self
    credentials.action = #selector(toggleCredentials)
    credentials.state = .off
    credentials.font = InterfaceType.actionFont
    credentials.toolTip = L("transfer.keychainHint")
    note.textColor = Design.muted
    note.lineBreakMode = .byTruncatingTail
    note.stringValue = L(exporting ? "transfer.exportNote" : "transfer.importNote")
    note.toolTip = note.stringValue
    summary.textColor = Design.accent
    submit.title = L(exporting ? "transfer.save" : "transfer.add")
    submit.useLocalKey("\r")
    submit.target = self
    submit.action = #selector(confirm)
    cancel.target = self
    cancel.action = #selector(close)
    cancel.useLocalKey("\u{1b}")
    for b in [cancel, submit] {
      b.bezelStyle = .rounded
      b.font = InterfaceType.actionFont
    }
    root.onResize = { [weak self] in self?.layout() }
    panel.initialFirstResponder = search
    panel.recalculateKeyViewLoop()
    layout()
    redraw()
  }

  private func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let inset: CGFloat = 20
    header.box(inset, h - 39, w - 2 * inset, 23)
    detail.box(inset, h - 61, w - (skipped.isHidden ? 40 : 198), 19)
    skipped.box(w - 165, h - 65, 147, 26)
    search.box(inset, h - 103, w - 255, 28)
    folderList.box(w - 222, h - 105, 205, 30)
    columns.box(0, h - 141, w, 29)
    let inner = w - 26
    select.box(16, 5, 22, 20)
    nameLabel.box(45, 6, inner * 0.43 - 45, 17)
    dbLabel.box(13 + floor(inner * 0.43), 6, inner * 0.21 - 8, 17)
    folderLabel.box(13 + floor(inner * 0.64), 6, inner * 0.36 - 102, 17)
    kindLabel.box(w - 109, 6, 85, 17)
    var bottom: CGFloat = 87
    if !credentials.isHidden { bottom += 28 }
    if !updateExisting.isHidden { bottom += 28 }
    updateExisting.box(inset, bottom - 32, w - 40, 25)
    scroll.box(13, bottom, inner, h - 141 - bottom)
    nothing.box(inset, floor(scroll.frame.midY) - 9, w - 40, 18)
    table.sizeLastColumnToFit()
    credentials.box(inset, 79, w - 40, 25)
    note.box(inset, 59, w - 40, 19)
    divider.box(0, 51, w, 1)
    let actions = DialogActions(width: w, centerY: 25)
    let start = actions.trailing(
      submit.isHidden ? [(cancel, 96)] : [(cancel, 96), (submit, source.isAce ? 140 : 112)])
    invert.box(start - 143, 10, 135, 30)
    summary.box(inset, 15, (invert.isHidden ? start : invert.frame.minX) - inset - 8, 20)
  }

  func numberOfRows(in tableView: NSTableView) -> Int { selection.visible.count }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView?
  {
    let key = NSUserInterfaceItemIdentifier("ConnectionTransfer")
    let cell =
      table.makeView(withIdentifier: key, owner: self) as? TransferCell
      ?? TransferCell(frame: .zero)
    cell.identifier = key
    let idx = selection.visible[row]
    let item = selection.rows[idx]
    let local = !item.str("sqlite").isEmpty
    cell.boxButton.tag = idx
    cell.boxButton.target = self
    cell.boxButton.action = #selector(check(_:))
    cell.boxButton.setAccessibilityLabel(item.str("name"))
    cell.boxButton.isHidden = !selection.canSelect(idx) || finished
    cell.boxButton.isEnabled = !working && !cell.boxButton.isHidden
    cell.boxButton.state = selection.chosen.contains(idx) ? .on : .off
    cell.titleLabel.stringValue = item.str("name")
    if selection.updating.contains(idx), !SQL.sameName(item.str("updateName"), item.str("name")) {
      cell.titleLabel.stringValue = item.str("updateName") + " → " + item.str("name")
    }
    cell.address.stringValue =
      local ? item.str("sqlite") : "\(item.str("user"))@\(item.str("host")):\(item.num("port"))"
    let dbs = item["databases"] as? [String] ?? []
    cell.database.stringValue =
      dbs.isEmpty
      ? (item.str("database").isEmpty ? "—" : item.str("database")) : dbs.joined(separator: ", ")
    cell.folder.stringValue =
      selection.paths[idx].isEmpty
      ? L("folder.root") : selection.paths[idx].joined(separator: " / ")
    let duplicate = !exporting && item.flag("duplicate")
    let kind =
      local ? "SQLite" : item.flag("tls") ? "TLS" : !item.str("ssh").isEmpty ? "SSH" : "TCP"
    let status: String
    if finished && !verified && selection.chosen.contains(idx) {
      status = L("transfer.unverified")
    } else if selection.updating.contains(idx) {
      status = L(verified && selection.chosen.contains(idx) ? "transfer.updated" : "transfer.update")
    } else if copied.contains(idx) {
      status = L("transfer.saved")
    } else if verified && selection.chosen.contains(idx) {
      status = L(duplicate ? "transfer.notSynced" : "transfer.imported")
    } else if duplicate && source.isAce {
      switch item.str("passwordState") {
      case "saved": status = L("transfer.saved")
      case "shared": status = L("transfer.shared")
      case "temporary": status = L("transfer.temporary")
      case "ambiguous": status = L("transfer.ambiguous")
      case "missing":
        if credentials.state == .on && !finished {
          status = L(selection.syncable.contains(idx) ? "transfer.syncOnly" : "transfer.unmatched")
        } else {
          status = L(
            localMatches?[idx] == nil && source.isInstalledAce
              ? "transfer.unmatched" : "transfer.existing")
        }
      default: status = L("transfer.duplicate")
      }
    } else {
      status = duplicate ? L("transfer.duplicate") : kind
    }
    cell.stateLabel.stringValue = status
    cell.stateLabel.textColor =
      (selection.syncable.contains(idx) || selection.updating.contains(idx)) && !finished
      ? Design.accent : duplicate ? (source.isAce ? Design.muted : .systemOrange) : Design.glyph
    cell.toolTip = [
      cell.titleLabel.stringValue, cell.address.stringValue, cell.database.stringValue,
      cell.folder.stringValue, kind, item.str("ssh"), item.str("ca"),
      profileLabel(item.str("environment")), status == kind ? "" : status,
      selection.updating.contains(idx) ? changedLabels(idx) : "",
    ]
    .filter { !$0.isEmpty }.joined(separator: " · ")
    return cell
  }

  func controlTextDidChange(_ notification: Notification) { filter() }
  @objc private func filter() {
    let i = folderList.indexOfSelectedItem - 1
    selection.filter(
      search.stringValue, under: selection.groups.indices.contains(i) ? selection.groups[i] : [])
    redraw()
  }
  @objc private func selectVisible() {
    guard select.isEnabled else { return }
    selection.selectVisible(
      !selection.selectableVisible.allSatisfy { selection.chosen.contains($0) })
    redraw()
  }
  @objc private func doubleClicked() { toggle(table.clickedRow) }
  private func toggle(_ row: Int) {
    guard !working, !finished, selection.visible.indices.contains(row) else { return }
    selection.toggle(selection.visible[row])
    redraw()
  }
  @objc private func check(_ sender: NSButton) {
    guard !working, !finished else { return }
    selection.toggle(sender.tag)
    redraw()
  }

  private func changedLabels(_ index: Int) -> String {
    let row = selection.rows[index]
    return (row["updateFields"] as? [String] ?? []).map { key in
      switch key {
      case "mode": return L("transfer.updateMode") + " · " + row.str("mode")
      case "folder": return L("transfer.folder")
      default: return L("ui.name")
      }
    }.joined(separator: ", ")
  }

  @objc private func toggleUpdates() {
    guard !working, !finished else { return }
    selection.setUpdateMode(updateExisting.state == .on)
    redraw()
  }

  @objc private func toggleCredentials() {
    guard !working, !finished, credentials.isEnabled else { return }
    guard credentials.state == .on else {
      setSource(nil)
      return
    }
    if source.isInstalledAce {
      setSource(source)
    } else {
      working = true
      redraw()
      LocalAce.load(in: panel) { [weak self] result in
        guard let self, self.panel.sheetParent != nil else { return }
        self.working = false
        switch result {
        case .success(let installed): self.setSource(installed)
        case .failure(let error):
          self.setSource(nil)
          if !(error is CancellationError) {
            notice(L("transfer.noAceTitle"), error.localizedDescription)
          }
        }
      }
    }
  }

  private func setSource(_ installed: ConnectionSource?) {
    matches = installed.map { localMatches ?? source.matchedCredentials(from: $0) } ?? [:]
    original = installed?.originalURL
    credentials.state = installed == nil ? .off : .on
    selection.setMatches(matches)
    redraw()
  }

  private func redraw() {
    defer { submit.refreshLocalHint(); cancel.refreshLocalHint() }
    let count = selection.chosen.count
    let available = selection.selectableVisible
    let checked = available.filter { selection.chosen.contains($0) }.count
    select.state = checked == 0 ? .off : checked == available.count ? .on : .mixed
    select.isHidden = finished || available.count < 2
    select.isEnabled = !working && !select.isHidden
    invert.isHidden = select.isHidden || checked == 0 || checked == available.count
    invert.isEnabled = !working && !invert.isHidden
    submit.isHidden = finished
    nothing.isHidden = !selection.visible.isEmpty
    let allowFolders = selection.rows.isEmpty && preview.num("folderCount") > 0
    if allowFolders { nothing.stringValue = L("transfer.emptyFolders") }
    submit.isEnabled = !working && !finished && (count > 0 || allowFolders)
    cancel.isEnabled = !working
    search.isEnabled = !working && !finished && !selection.rows.isEmpty
    folderList.isEnabled = search.isEnabled && !selection.groups.isEmpty
    if !credentials.isHidden {
      let capable = preview.flag("passwordSync")
      let existing =
        localMatches.map { selection.candidates.intersection($0.keys).count }
        ?? selection.candidates.count
      let possible =
        existing > 0
        || selection.rows.indices.contains { i in
          !selection.rows[i].flag("duplicate") && (localMatches == nil || localMatches?[i] != nil)
        }
      credentials.isEnabled = search.isEnabled && capable && possible
      if (!capable || !possible) && selection.rows.allSatisfy({ $0.flag("duplicate") }) {
        submit.isHidden = true
        cancel.title = L("ui.close")
        cancel.refreshLocalHint()
      }
      let updates = selection.syncCount
      if updates > 0 || (count == 0 && existing > 0) {
        submit.title = L(count > updates ? "transfer.importAndSync" : "transfer.syncPasswords")
      } else {
        submit.title = L("transfer.add")
      }
      if !capable {
        note.stringValue = L("transfer.restart")
      } else if !possible {
        note.stringValue = L(
          selection.candidates.isEmpty && selection.rows.allSatisfy { $0.flag("duplicate") }
            ? "transfer.noTargets" : "transfer.noMatches")
      } else if credentials.state == .on && !working {
        let matched = selection.chosen.filter { matches[$0] != nil }.count
        if matches.isEmpty || (matched == 0 && count > 0) {
          note.stringValue = L("transfer.noMatches")
        } else if matched == count {
          note.stringValue = L("transfer.authorize")
        } else {
          note.stringValue = L("transfer.matchCount", ["n": String(matched)])
        }
      } else if existing > 0 {
        note.stringValue = L(
          source.isInstalledAce ? "transfer.syncHint" : "transfer.pendingMatches",
          ["n": String(existing)])
      } else {
        note.stringValue = L(source.isInstalledAce ? "transfer.importNote" : "transfer.verifyLocal")
      }
      note.toolTip = note.stringValue
    }
    updateExisting.isEnabled = search.isEnabled
    if !updateExisting.isHidden && !finished {
      if !selection.editExisting && credentials.isHidden {
        note.stringValue = L("transfer.importNote")
        submit.title = L("transfer.add")
      }
      if selection.editExisting {
        let hasNew = selection.rows.contains { !$0.flag("duplicate") }
        if !hasNew { credentials.isEnabled = false }
        submit.title = L(count > selection.updateCount ? "transfer.apply" : "transfer.update")
        note.stringValue = L("transfer.updateNote")
      }
      note.toolTip = note.stringValue
      submit.isHidden = false
      cancel.title = L("ui.cancel")
      cancel.refreshLocalHint()
    }
    skipped.isEnabled = !working
    layout()
    table.reloadData()
    if !finished {
      if working {
        summary.stringValue = L("transfer.working")
      } else if allowFolders {
        summary.stringValue = L("transfer.foldersOnly", ["n": String(preview.num("folderCount"))])
      } else {
        summary.stringValue = L(
          "transfer.selection", ["n": String(count), "total": String(selection.rows.count)])
      }
    }
  }

  private func showSkipped() {
    showText(L("transfer.skippedTitle"), source.skipped.joined(separator: "\n"), code: false)
  }
  @objc func close() {
    guard !working else { return }
    panel.sheetParent?.endSheet(panel)
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    close()
    return false
  }
}

extension ConnectionTransferSheet {
  @objc fileprivate func confirm() {
    guard submit.isEnabled, !working, !finished else { return }
    if exporting {
      chooseDestination()
      return
    }
    let selection = self.selection
    if selection.updateCount > 0 {
      let lines = selection.chosen.intersection(selection.updating).sorted().map { index in
        let item = selection.rows[index]
        let folder = selection.paths[index].isEmpty ? L("folder.root") : selection.paths[index].joined(separator: " / ")
        return item.str("updateName") + " → " + item.str("name") + " · " + folder + " · " + changedLabels(index)
      }
      let table = NSTextView()
      let area = scrollPane(table)
      area.box(0, 0, 562, min(235, max(72, CGFloat(lines.count) * 24 + 20)))
      table.isEditable = false
      table.isRichText = false
      table.font = InterfaceType.actionFont
      table.isVerticallyResizable = true
      table.autoresizingMask = .width
      table.textContainer?.widthTracksTextView = true
      table.textContainerInset = NSSize(width: 8, height: 8)
      table.string = lines.joined(separator: "\n")
      table.scrollToBeginningOfDocument(nil)
      guard FormDialog(L("transfer.reviewUpdates", ["n": String(lines.count)]), L("transfer.updatesPreserved"),
        confirm: submit.title, content: area, symbol: "arrow.triangle.2.circlepath").run() else { return }
    }
    if !source.isAce && !selection.editExisting && selection.chosen.contains(where: { selection.rows[$0].flag("duplicate") }),
      !alert(L("transfer.keepDuplicates"), L("transfer.keepNote"), confirm: submit.title)
    {
      return
    }
    let matches = credentials.state == .on && credentials.isEnabled ? self.matches : [:]
    let planned = selection.credentialTargets(matches)
    if !planned.lookups.isEmpty {
      var note = L("transfer.passwordCount", ["n": String(planned.lookups.count)])
      if planned.unmatched > 0 {
        note += "\n" + L("transfer.unmatchedCount", ["n": String(planned.unmatched)])
      }
      guard alert(L("transfer.keychain"), note, confirm: submit.title) else { return }
    }
    let acknowledged = planned.lookups.isEmpty ? 0 : planned.unmatched
    working = true
    redraw()
    let source = self.source
    let original = self.original
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result {
        try TransferBatch(
          selection: selection, source: source, matches: matches, original: original)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.panel.sheetParent != nil else { return }
        do {
          let batch = try result.get()
          if batch.missing > acknowledged {
            if batch.sync.isEmpty && batch.indices.isEmpty && batch.updates.isEmpty {
              throw PierError(L("transfer.noPasswords"))
            }
            guard
              alert(
                L("transfer.missingPasswords"),
                L(
                  "transfer.missingNote",
                  [
                    "n": String(batch.missing), "new": String(batch.indices.count),
                    "sync": String(batch.sync.count), "updates": String(batch.updates.count),
                  ]),
                confirm: L("ui.continue"))
            else {
              self.working = false
              self.redraw()
              return
            }
          }
          self.apply(batch)
        } catch { self.failed(error) }
      }
    }
  }

  private func apply(_ batch: TransferBatch) {
    let indices = batch.indices
    let sync = batch.sync
    let updatedIDs = batch.updates.map { $0.str("id") }
    let targetIDs = sync.map { $0.str("id") }
    let remembered = Set(batch.credentials.map { $0.num("index") })
    let selectedDuplicates =
      !source.isAce && indices.contains { selection.rows[$0].flag("duplicate") }
    var request: Object = [
      "op": "importConnections", "token": preview.str("token"), "document": source.document,
      "indices": indices, "allowDuplicates": selectedDuplicates,
      "allFolders": sync.isEmpty && indices.count == selection.rows.count,
      "credentials": batch.credentials,
    ]
    if !sync.isEmpty { request["sync"] = sync }
    if !batch.updates.isEmpty { request["updates"] = batch.updates }
    RPC.send(request) { [weak self] result in
      guard let self else { return }
      if case .failure(let e) = result, let error = e as? PierError, error.serverReply {
        self.failed(error)
        return
      }
      guard let receipt = try? result.get() as? Object,
        let ids = receipt["ids"] as? [String], Set(ids).count == indices.count,
        ids.count == indices.count,
        receipt.num("remembered") == remembered.count, receipt.num("imported") == ids.count,
        receipt.num("updated") == updatedIDs.count,
        (receipt["updatedIDs"] as? [String] ?? []) == updatedIDs,
        Set(updatedIDs).count == updatedIDs.count, Set(updatedIDs).isDisjoint(with: ids + targetIDs),
        receipt.num("synced") == targetIDs.count,
        (receipt["syncedIDs"] as? [String] ?? []) == targetIDs,
        Set(targetIDs).count == targetIDs.count, Set(targetIDs).isDisjoint(with: ids)
      else {
        self.uncertain()
        return
      }
      RPC.send(["op": "connectionLibrary"]) { [weak self] response in
        guard let self, let data = try? response.get() as? Object,
          let profiles = data["profiles"] as? [Object], let wire = data["layout"] as? Object,
          let layout = try? FavoriteFolders.decode(wire, collapsed: [])
        else {
          self?.uncertain()
          return
        }
        let byID = Dictionary(grouping: profiles, by: { $0.str("id") })
        func normalized(_ part: String) -> String {
          part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        for (index, id) in zip(indices, ids) {
          let expected = self.selection.rows[index]
          guard let matches = byID[id], matches.count == 1, let row = matches.first,
            !row.flag("mcp"), row.flag("remember") == remembered.contains(index),
            ["name", "host", "user", "database", "sqlite", "ssh", "mode", "environment", "ca"]
              .allSatisfy({
                row.str($0) == expected.str($0)
              }), row.num("port") == expected.num("port"), row.flag("tls") == expected.flag("tls"),
            row.flag("readonly") == expected.flag("readonly"),
            (row["databases"] as? [String] ?? []) == (expected["databases"] as? [String] ?? []),
            layout.ancestors(id).map({ normalized(layout.name($0)) })
              == self.selection.paths[index].map(normalized)
          else {
            self.uncertain()
            return
          }
        }
        for target in sync {
          let expected = self.selection.rows[target.num("index")]
          guard let matches = byID[target.str("id")], matches.count == 1, let row = matches.first,
            row.flag("remember"), !row.flag("locked"), !row.flag("mcp"),
            expected.num("targetRevision") < Int.max,
            row.num("revision") == expected.num("targetRevision") + 1,
            row.str("host").lowercased() == expected.str("host").lowercased(),
            row.num("port") == expected.num("port"), row.flag("tls") == expected.flag("tls"),
            ["user", "database", "sqlite", "ssh", "ca"].allSatisfy({
              row.str($0) == expected.str($0)
            }),
            (row["databases"] as? [String] ?? []) == (expected["databases"] as? [String] ?? [])
          else {
            self.uncertain()
            return
          }
        }
        var refreshed = [Object]()
        for change in batch.updates {
          let index = change.num("index"), id = change.str("id")
          let expected = self.selection.rows[index]
          guard let matching = byID[id], matching.count == 1, let actual = matching.first,
            actual.num("viewRevision") == change.num("viewRevision") + 1,
            TransferSelection.preserved(actual, against: expected),
            SQL.sameName(actual.str("name"), expected.str("name")), actual.str("mode") == expected.str("mode"),
            layout.ancestors(id).map({ normalized(layout.name($0)) }) == self.selection.paths[index].map(normalized)
          else { self.uncertain(); return }
          refreshed.append(actual)
        }
        for window in (NSApp.delegate as? App)?.windows ?? [] {
          for row in refreshed { window.applyPresentation(row) }
        }
        if let first = ids.first ?? targetIDs.first ?? updatedIDs.first {
          self.firstImported = first
        } else {
          // A document of empty folders still has a meaningful destination.
          guard let tree = self.preview["layout"] as? Object,
            let source = try? FavoriteFolders.decode(tree, collapsed: []),
            let root = source.folders.first(where: { source.parent($0.id).isEmpty }),
            let destination = layout.folders.first(where: {
              layout.parent($0.id).isEmpty && normalized($0.name) == normalized(root.name)
            })
          else {
            self.uncertain()
            return
          }
          self.firstImported = destination.id
        }
        self.working = false
        self.verified = true
        if remembered.isEmpty && updatedIDs.isEmpty {
          self.close()
        } else {
          self.finished = true
          self.copied = remembered
          self.header.stringValue = L("transfer.finished")
          self.summary.stringValue = L(
            "transfer.result",
            [
              "new": String(ids.count), "saved": String(remembered.count),
              "sync": String(sync.count),
            ])
          self.cancel.title = L("ui.close")
          self.cancel.refreshLocalHint()
          self.cancel.useLocalKey("\r")
          self.credentials.isHidden = true
          self.updateExisting.isHidden = true
          if !updatedIDs.isEmpty {
            self.summary.stringValue = L("transfer.changedResult",
              ["new": String(ids.count), "updated": String(updatedIDs.count), "saved": String(remembered.count)])
          }
          self.note.stringValue = L(updatedIDs.isEmpty ? "transfer.copied" : "transfer.updatesPreserved")
          self.note.toolTip = self.note.stringValue
          self.search.stringValue = ""
          self.folderList.selectItem(at: 0)
          self.filter()
        }
      }
    }
  }

  fileprivate func chooseDestination() {
    let picker = NSSavePanel()
    picker.allowedContentTypes = [.json]
    picker.nameFieldStringValue = "Connections.sqlpier.json"
    picker.beginSheetModal(for: panel) { [weak self] result in
      guard let self, result == .OK, let url = picker.url else { return }
      let active = self.owner?.directory.document ?? ""
      let destination = url.deletingLastPathComponent().resolvingSymlinksInPath()
        .standardizedFileURL
      if !active.isEmpty,
        URL(fileURLWithPath: active).deletingLastPathComponent().resolvingSymlinksInPath()
          .standardizedFileURL == destination
      {
        self.failed(PierError(L("transfer.destination")))
        return
      }
      let output: AtomicOutput
      do { output = try AtomicOutput(url) } catch {
        self.failed(error)
        return
      }
      self.working = true
      self.redraw()
      let ids = self.selection.chosen.sorted().map { self.selection.rows[$0].str("id") }
      var request: Object = [
        "op": "exportConnections", "generation": self.preview.str("generation"),
      ]
      if ids.count != self.selection.rows.count { request["ids"] = ids }
      let command = request
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let result = Result {
          guard let reply = try RPC.call(command) as? Object,
            reply.num("count") == ids.count,
            let bytes = (reply["document"] as? String)?.data(using: .utf8)
          else { throw PierError(L("transfer.invalid")) }
          try output.save(progress: Progress(totalUnitCount: 1)) { try $0.write(contentsOf: bytes) }
        }
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          switch result {
          case .success:
            self.working = false
            self.close()
          case .failure(let error): self.failed(error)
          }
        }
      }
    }
  }

  fileprivate func failed(_ error: Error) {
    working = false
    redraw()
    if !(error is CancellationError) { notice(L("transfer.failed"), error.localizedDescription) }
  }

  fileprivate func uncertain() {
    finished = true
    working = false
    updateExisting.isHidden = true
    credentials.isHidden = true
    note.stringValue = L("ui.outcome_unknown_verify_state")
    note.toolTip = note.stringValue
    summary.stringValue = L("transfer.unknown")
    summary.textColor = .systemOrange
    cancel.title = L("ui.close")
    cancel.refreshLocalHint()
    redraw()
    notice(L("transfer.unknown"), L("ui.outcome_unknown_verify_state"))
  }
}

#if SQLPIER_UI_TESTS
  extension ConnectionTransferSheet {
    static func checkConnectionTransfer(_ owner: MainWindow, _ home: String, app: App) {
      func wait(_ condition: () -> Bool) {
        let until = Date().addingTimeInterval(8)
        while !condition() && Date() < until {
          RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(condition())
      }
      guard let host = owner.window, let page = owner.startPage, let folder = previewFolder,
        host.alphaValue == 0, owner.directory.document == home + "/connections.json"
      else {
        print(
          "Library home check", owner.startPage != nil, owner.window?.alphaValue == 0,
          owner.directory.document == home + "/connections.json")
        exit(85)
      }
      let paths = app.menuPaths(NSApp.mainMenu!)
      for key in ["transfer.ace", "transfer.file", "transfer.export", "transfer.reveal"] {
        let route = [L("ui.file"), L("transfer.manage"), L(key)].joined(separator: " › ")
        precondition(paths.contains("\t" + route), route)
      }
      app.snapshot(page, "transfer-start", folder)
      func node(_ name: String, _ db: String, _ tls: Bool) -> Object {
        [
          "name": name, "user": "reader", "host": "demo.example.invalid", "port": 3306,
          "database": db, "id": 100, "type": 0, "useSSL": tls,
        ]
      }
      let libraryRows = (1...92).map { number in
        node("Reporting · \(number)", "report_\(number)", true)
      }
      let fixtureURL = ConnectionSource.aceURL
      precondition(
        fixtureURL.deletingLastPathComponent().resolvingSymlinksInPath().path
          == URL(fileURLWithPath: home, isDirectory: true).resolvingSymlinksInPath().path)
      let data = try! PropertyListSerialization.data(
        fromPropertyList: [
          "Favorites Root": ["Children": [["Name": "Analytics", "Children": libraryRows]]]
        ], format: .binary, options: 0)
      try! data.write(to: fixtureURL, options: .withoutOverwriting)
      let fixture = try! ConnectionSource.load(fixtureURL, installedAce: true)
      precondition(fixture.originalURL == fixtureURL && fixture.credentials.count == 92)
      let unverified = try! ConnectionSource.load(fixtureURL)
      precondition(unverified.credentials.isEmpty && unverified.isAce && !unverified.isInstalledAce)
      let picker = LocalAce.picker(for: fixtureURL)
      precondition(
        !picker.allowsMultipleSelection && picker.canChooseFiles && !picker.canChooseDirectories)
      precondition(!picker.resolvesAliases && picker.prompt == L("transfer.allowRead"))
      // Simulate TCC and the native picker. Never access installed favorites,
      // display a real panel, or look up any credentials in this fixture.
      for scenario in ["allowed", "granted", "cancelled", "wrong", "denied", "invalid"] {
        var reads = 0
        var prompts = 0
        var result: Result<ConnectionSource, Error>?
        LocalAce.load(
          in: host,
          read: { url in
            precondition(url == ConnectionSource.aceURL)
            reads += 1
            if scenario == "invalid" { throw AceFileError.invalid }
            if scenario == "allowed" || (scenario == "granted" && reads == 2) { return fixture }
            throw AceFileError.denied
          },
          choose: { window, next in
            prompts += 1
            precondition(window === host && prompts == 1)
            next(
              scenario == "cancelled"
                ? nil
                : scenario == "wrong"
                  ? fixtureURL.deletingLastPathComponent().appendingPathComponent("Export.plist")
                  : ConnectionSource.aceURL)
          }, completion: { result = $0 }
        )
        wait { result != nil }
        precondition(prompts == (["allowed", "invalid"].contains(scenario) ? 0 : 1))
        precondition(reads == (["granted", "denied"].contains(scenario) ? 2 : 1))
        switch result! {
        case .success(let loaded):
          precondition(["allowed", "granted"].contains(scenario) && loaded.isInstalledAce)
        case .failure(let error):
          switch scenario {
          case "cancelled": precondition(error is CancellationError)
          case "denied": precondition(error as? AceFileError == .denied)
          case "wrong": precondition(error as? AceFileError == .wrongFile)
          case "invalid": precondition(error as? AceFileError == .invalid)
          default: preconditionFailure()
          }
        }
      }
      var many =
        try! RPC.call(["op": "previewConnections", "document": fixture.document]) as! Object
      var entries = many["rows"] as! [Object]
      for i in entries.indices {
        entries[i]["duplicate"] = true
        entries[i]["passwordState"] = i == 0 ? "saved" : "missing"
        if i > 0 {
          entries[i]["targetID"] = "existing-\(i)"
          entries[i]["targetRevision"] = 3
        }
      }
      many["rows"] = entries
      let sync = try! owner.presentTransfer(fixture, preview: many, exporting: false, host: host)
      precondition(sync.credentials.isEnabled && !sync.credentials.isHidden)
      precondition(sync.selection.chosen.isEmpty && !sync.submit.isEnabled && sync.invert.isHidden)
      precondition(sync.note.stringValue.contains("91"))
      sync.panel.appearance = NSAppearance(named: .aqua)
      app.snapshot(sync.root, "transfer-before-sync", folder)
      sync.credentials.performClick(nil)
      precondition(sync.selection.chosen == Set(1...91) && sync.submit.isEnabled)
      precondition(sync.submit.title == L("transfer.syncPasswords"))
      for name in ["light", "dark"] {
        sync.panel.appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua)
        sync.panel.setContentSize(
          name == "light" ? NSSize(width: 746, height: 504) : NSSize(width: 660, height: 432))
        sync.layout()
        sync.root.layoutSubtreeIfNeeded()
        precondition(!sync.invert.frame.intersects(sync.cancel.frame))
        precondition(!sync.submit.frame.intersects(sync.cancel.frame))
        precondition(!sync.credentials.frame.intersects(sync.note.frame))
        precondition(sync.note.intrinsicContentSize.width <= sync.note.frame.width)
        app.snapshot(sync.root, "transfer-sync-" + name, folder)
      }
      sync.credentials.performClick(nil)
      precondition(sync.selection.chosen.isEmpty && !sync.submit.isEnabled)
      sync.close()
      wait { !owner.transferring && host.attachedSheet == nil }

      // Standalone exports keep the same option. Verifying them with the
      // simulated local source enables a single combined import action.
      let portable = try! ConnectionSource.ace(
        PropertyListSerialization.data(
          fromPropertyList: ["SPConnectionFavorites": libraryRows],
          format: .binary, options: 0), title: "SequelAceFavorites.plist", local: false)
      entries[1]["duplicate"] = false
      entries[1]["passwordState"] = ""
      many["rows"] = entries
      let mixed = try! owner.presentTransfer(portable, preview: many, exporting: false, host: host)
      precondition(
        !mixed.credentials.isHidden && mixed.credentials.isEnabled && mixed.selection.chosen == [1])
      precondition(mixed.submit.title == L("transfer.add"))
      mixed.credentials.performClick(nil)
      wait { !mixed.working }
      precondition(mixed.original == fixtureURL && mixed.matches.count == 92)
      precondition(
        mixed.submit.title == L("transfer.importAndSync") && mixed.selection.syncCount == 90)
      precondition(mixed.invert.isHidden && mixed.submit.isEnabled)
      mixed.panel.appearance = NSAppearance(named: .aqua)
      app.snapshot(mixed.root, "transfer-mixed", folder)
      mixed.close()
      wait { !owner.transferring && host.attachedSheet == nil }
      var completePreview = many
      completePreview["rows"] = entries.map { row in
        row.merging(["duplicate": true, "passwordState": "saved"]) { _, new in new }
      }
      let done = try! owner.presentTransfer(
        fixture, preview: completePreview, exporting: false, host: host)
      precondition(done.submit.isHidden && done.invert.isHidden && done.select.isHidden)
      precondition(!done.credentials.isEnabled && done.cancel.title == L("ui.close"))
      done.close()
      wait { !owner.transferring && host.attachedSheet == nil }
      var updates = many
      var sampleRows = entries
      sampleRows[0].merge(["duplicate": true, "updateID": "local", "updateName": "Old",
        "updateRevision": 3, "updateAccessRevision": 2, "updateMCP": true,
        "updateReadonly": false, "updateRemember": true, "updateViewRevision": 4, "updateFields": ["name"]]) { _, new in new }
      updates["profileUpdates"] = true
      updates["rows"] = sampleRows
      let update = try! owner.presentTransfer(fixture, preview: updates, exporting: false, host: host)
      precondition(!update.updateExisting.isHidden && update.updateExisting.isEnabled)
      update.updateExisting.performClick(nil)
      precondition(!update.selection.chosen.contains(0) && update.selection.canSelect(0))
      update.toggle(0)
      precondition(update.selection.updateCount == 1 && update.submit.isEnabled)
      precondition(!update.credentials.frame.intersects(update.updateExisting.frame))
      update.finished = true
      let unknown = update.tableView(update.table, viewFor: nil, row: 0) as? TransferCell
      precondition(unknown?.stateLabel.stringValue == L("transfer.unverified"))
      update.verified = true
      let verified = update.tableView(update.table, viewFor: nil, row: 0) as? TransferCell
      precondition(verified?.stateLabel.stringValue == L("transfer.updated"))
      update.verified = false
      update.finished = false
      update.updateExisting.performClick(nil)
      precondition(!update.selection.chosen.contains(0))
      update.close()
      wait { !owner.transferring && host.attachedSheet == nil }
      many["passwordSync"] = false
      let legacy = try! owner.presentTransfer(portable, preview: many, exporting: false, host: host)
      precondition(
        !legacy.credentials.isEnabled && legacy.note.stringValue == L("transfer.restart"))
      legacy.close()
      wait { !owner.transferring && host.attachedSheet == nil }
      let sample = node("Sales · Local", "sales", false)
      var unsupported = sample
      unsupported["type"] = 1
      let group: Object = [
        "Name": "Development",
        "Children": [
          sample, node("Warehouse", "warehouse", true), node("Reporting", "reports", false),
        ],
      ]
      let raw = try! PropertyListSerialization.data(
        fromPropertyList: [
          "Favorites Root": ["Children": [group, node("Sales 2", "sales", false), unsupported]]
        ], format: .binary, options: 0)
      let source = try! ConnectionSource.ace(raw, title: "Sequel Ace", local: true)
      let preview =
        try! RPC.call(["op": "previewConnections", "document": source.document]) as! Object
      owner.connectionForm("")
      precondition(
        owner.embedded?.editor?.original == nil && owner.embedded?.editor?.dirty == false)
      let sheet = try! owner.presentTransfer(source, preview: preview, exporting: false, host: host)
      precondition(sheet.panel.alphaValue == 0 && owner.transferring)
      precondition(sheet.selection.chosen == [0, 1, 2] && sheet.credentials.state == .off)
      for name in ["light", "dark"] {
        sheet.panel.appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua)
        sheet.panel.setContentSize(
          name == "light" ? NSSize(width: 746, height: 504) : NSSize(width: 660, height: 432))
        sheet.layout()
        sheet.root.layoutSubtreeIfNeeded()
        precondition(!sheet.submit.frame.intersects(sheet.cancel.frame))
        precondition(!sheet.search.frame.intersects(sheet.folderList.frame))
        precondition(sheet.table.numberOfRows == 4 && sheet.submit.isEnabled)
        app.snapshot(sheet.root, "transfer-" + name, folder)
      }
      precondition(sheet.invert.isHidden && sheet.select.isEnabled)
      sheet.select.performClick(nil)
      precondition(sheet.selection.chosen.isEmpty && sheet.invert.isHidden)
      sheet.select.performClick(nil)
      precondition(sheet.selection.chosen == [0, 1, 2])
      sheet.search.stringValue = "warehouse"
      sheet.filter()
      precondition(sheet.selection.visible == [1])
      precondition(sheet.invert.isHidden && sheet.select.isHidden)
      sheet.toggle(0)
      precondition(sheet.selection.chosen == [0, 2])
      sheet.search.stringValue = ""
      sheet.filter()
      precondition(!sheet.invert.isHidden && sheet.invert.isEnabled)
      sheet.invert.performClick(nil)
      precondition(sheet.selection.chosen == [1])
      sheet.invert.performClick(nil)
      precondition(sheet.selection.chosen == [0, 2])
      sheet.confirm()
      wait {
        sheet.firstImported != nil && host.attachedSheet == nil && owner.profiles.count == 3
          && owner.embedded?.editor?.original?.str("id") == sheet.firstImported
      }
      let list = owner.embedded!
      precondition(list.library.folders.count == 1)
      precondition(
        list.context(false).items.contains { $0.identifier?.rawValue == "transfer.file" })
      app.snapshot(list.root, "transfer-saved", folder)
      let path = URL(fileURLWithPath: owner.directory.document)
      var doc = try! JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! Object
      var items = doc["connections"] as! [Object]
      items[0]["name"] = "External"
      doc["connections"] = items
      try! JSONSerialization.data(withJSONObject: doc).write(to: path, options: .atomic)
      wait { list.profiles.contains { $0.str("name") == "External" } }
      let editor = list.editor!
      editor.name.stringValue = "Unsaved"
      items[0]["name"] = "External 2"
      doc["connections"] = items
      try! JSONSerialization.data(withJSONObject: doc).write(to: path)
      wait { owner.profiles.contains { $0.str("name") == "External 2" } }
      wait { list.refreshPending }
      precondition(list.editor === editor && editor.name.stringValue == "Unsaved")
      editor.name.stringValue = editor.original!.str("name")
      let second = items[1].str("id")
      let index = (0..<list.table.numberOfRows).first {
        (list.table.item(atRow: $0) as? FavoriteNode)?.id == second
      }!
      list.table.selectRowIndexes([index], byExtendingSelection: false)
      wait { !list.refreshPending && list.profiles.contains { $0.str("name") == "External 2" } }
      precondition(list.editor?.original?.str("id") == second)
      let before = try! Data(contentsOf: path)
      let exporter = ConnectionSource(
        document: String(decoding: before, as: UTF8.self), title: "SQLPier")
      let exportData = try! RPC.call(["op": "exportConnections"]) as! Object
      let listing =
        try! RPC.call([
          "op": "previewConnections", "document": exportData.str("document"), "exporting": true,
        ]) as! Object
      let exportSheet = try! owner.presentTransfer(
        exporter, preview: listing, exporting: true, host: host)
      precondition(exportSheet.credentials.isHidden && exportSheet.selection.chosen.count == 2)
      exportSheet.close()
      wait { !owner.transferring && host.attachedSheet == nil }
      precondition(try! Data(contentsOf: path) == before)
      precondition(
        displayError("connections[0]: invalid mode") == "connections[0] · " + L("transfer.badMode"))
      precondition(
        displayError("folders[1]: duplicate sibling name") == "folders[1] · "
          + L("transfer.duplicateGroup"))
      owner.connectionForm("")
      let directoryOnly = ConnectionSource(
        document:
          #"{"format":"sqlpier.connections/1","connections":[],"folders":[{"name":"Team","id":"team"}]}"#,
        title: "Team")
      let tree =
        try! RPC.call(["op": "previewConnections", "document": directoryOnly.document]) as! Object
      let folders = try! owner.presentTransfer(
        directoryOnly, preview: tree, exporting: false, host: host)
      precondition(folders.submit.isEnabled && !folders.search.isEnabled)
      folders.confirm()
      wait {
        folders.firstImported != nil && !owner.transferring
          && list.currentNode?.id == folders.firstImported
      }
      precondition(
        list.library.name(folders.firstImported!) == "Team" && list.currentNode?.group == true)
      let settings = app.settings
      settings.window?.alphaValue = 0
      settings.window?.ignoresMouseEvents = true
      settings.subpage = 1
      settings.display(3)
      func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }
      wait { settings.ready }
      let versions = allViews(settings.root).first { $0.identifier?.rawValue == "mcp.components" } as! NSTextField
      let running = try! RPC.call(["op": "status"]) as! Object
      precondition(running.strictFlag("running") == true && running.strictInt("pid") != nil)
      precondition(versions.stringValue == MCPProbe.Components(service: running).label)
      let actions = allViews(settings.root).compactMap { $0 as? Button }
      let copy = actions.first { $0.title == L("settings.copy") }!
      let example = actions.first { $0.title == L("settings.copyExample") }!
      precondition(
        example.toolTip?.contains("list_connections") == true
          && !copy.frame.intersects(example.frame))
      app.snapshot(settings.root, "transfer-client", folder)
      let test = actions.first { $0.title == L("mcpTest.startCheck") }!
      precondition(test.isEnabled)
      test.performClick(nil)
      wait { test.title == L("mcpTest.startCheck") }
      let expected = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
      let fields = allViews(settings.root).compactMap { $0 as? NSTextField }
      precondition(fields.contains { $0.stringValue == expected.guidance })
      precondition(fields.contains { $0.stringValue == expected.components.label })
      app.snapshot(settings.root, "transfer-mcp-diagnostics", folder)

      // 页面停留在离线快照，接入测试则连到当前隔离服务。只有手动刷新才整体更新状态。
      let send = settings.access.sender
      settings.access.sender = { request, reply in
        precondition(request.str("op") == "status")
        reply(.success(["running": false]))
      }
      settings.display(3)
      settings.access.sender = send
      func text(_ id: String) -> String {
        let field = allViews(settings.root).first { $0.identifier?.rawValue == id } as! NSTextField
        return field.stringValue
      }
      let keys = ["mcp.components", "mcp.comparison", "mcp.stdio", "mcp.httpStatus"]
      let offline = keys.map(text)
      precondition(settings.ready && text("mcp.httpStatus") == L("mcpHttp.offline"))
      let buttons = allViews(settings.root).compactMap { $0 as? Button }
      let retry = buttons.first { $0.title == L("mcpTest.startCheck") }!
      retry.performClick(nil)
      wait { retry.title == L("mcpTest.startCheck") }
      precondition(text("mcp.diagnosis") == L("mcpTest.refreshStatus") && keys.map(text) == offline)
      buttons.first { $0.title == L("ui.refresh") }!.performClick(nil)
      wait { settings.ready }
      precondition(text("mcp.components") == expected.components.label)
      precondition(text("mcp.comparison").contains(L("mcpTest.matches")))
      precondition(text("mcp.httpStatus") == L("mcpHttp.off") && text("mcp.stdio") == L("mcpTest.bridges", ["count": "0"]))
      print("MCP: successful probe preserves offline snapshot until full manual refresh OK")

      // 只模拟关闭，不访问钥匙串。相同版本的新后台拒绝旧 revision，回读必须替换整个页面。
      func snapshot(_ pid: Int, bridges: Int, sessions: Int, owner: Any) -> Object {
        var state = running
        state["pid"] = pid
        state["desktopOwner"] = owner
        state["stdioBridges"] = bridges
        state["mcpHttp"] = ["revision": UUID().uuidString, "enabled": true, "running": true,
                            "port": 49152, "sessions": sessions] as Object
        return state
      }
      let a = snapshot(4242, bridges: 1, sessions: 2, owner: Int(getpid()))
      let b = snapshot(5252, bridges: 0, sessions: 0, owner: NSNull())
      var requests = [String]()
      settings.access.sender = { request, reply in
        let op = request.str("op")
        requests.append(op)
        switch requests.count {
        case 1: precondition(op == "status"); reply(.success(a))
        case 2, 4:
          let prior = requests.count == 2 ? a : b
          precondition(op == "configureMcpHttp" && request.strictFlag("enabled") == false)
          precondition(request.str("revision") == (prior["mcpHttp"] as! Object).str("revision"))
          reply(.failure(PierError("HTTP settings changed")))
        case 3: precondition(op == "status"); reply(.success(b))
        case 5: precondition(op == "status"); reply(.failure(PierError("offline")))
        default: preconditionFailure("Unexpected extra HTTP request")
        }
      }
      settings.display(3)
      let controls = allViews(settings.root)
      let toggle = controls.compactMap { $0 as? NSSwitch }.first!
      let restart = controls.compactMap { $0 as? Button }.first { $0.title == L("profiles.relaunch") }!
      precondition(restart.isEnabled && toggle.isEnabled && toggle.state == .on)
      precondition(text("mcp.stdio") == L("mcpTest.bridges", ["count": "1"]))
      precondition(text("mcp.httpStatus") == L("mcpHttp.sessions", ["count": "2"]))
      toggle.sendAction(toggle.action, to: toggle.target)
      wait { !settings.access.busy }
      precondition(requests == ["status", "configureMcpHttp", "status"])
      precondition(!restart.isEnabled && restart.toolTip == L("status.externalHelp"))
      precondition(text("mcp.httpStatus") == L("mcpHttp.sessions", ["count": "0"]))
      precondition(text("mcp.stdio") == L("mcpTest.bridges", ["count": "0"]))
      precondition(text("mcp.diagnosis") == L("mcpHttp.rechecked"))
      let details = controls.compactMap { $0 as? Button }.first { $0.title == L("mcpTest.details") }!
      details.performClick(nil)
      let popover = settings.clients!.popover
      let popup = popover.contentViewController!.view
      precondition(allViews(popup).contains { ($0 as? NSTextField)?.stringValue == MCPProbe.Components.launchInfo(b) })
      popover.close()
      toggle.sendAction(toggle.action, to: toggle.target)
      wait { !settings.access.busy }
      settings.access.sender = send
      precondition(requests == ["status", "configureMcpHttp", "status", "configureMcpHttp", "status"])
      precondition(!restart.isEnabled && !toggle.isEnabled && text("mcp.comparison").isEmpty)
      precondition(text("mcp.stdio") == L("mcpTest.noCount") && text("mcp.httpStatus") == L("mcpHttp.unavailable"))
      precondition(text("mcp.diagnosis") == L("mcpHttp.saveFailed"))
      print("MCP: HTTP readback replaces service identity and both counts, failure clears stale state, no replay OK")
      print("Connection transfer, selection, credential-free import and external edits OK")
    }
  }
#endif
