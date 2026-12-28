import AppKit
import UniformTypeIdentifiers

enum TransferAction {
  case localAce, file, export
}

/// A denied container read is recoverable only through explicit file selection.
/// The picker never downgrades a local import to an untrusted export.
enum LocalAce {
  static func picker(for original: URL = ConnectionSource.aceURL) -> NSOpenPanel {
    let panel = Connections.filePanel(message: L("transfer.chooseOriginal"))
    panel.prompt = L("transfer.allowRead")
    panel.directoryURL = original.deletingLastPathComponent()
    panel.allowedContentTypes = [.propertyList]
    panel.resolvesAliases = false
    return panel
  }

  static func load(
    in host: NSWindow,
    read: @escaping (URL) throws -> ConnectionSource = {
      try ConnectionSource.load($0, installedAce: true)
    },
    choose: @escaping (NSWindow, @escaping (URL?) -> Void) -> Void = { window, selected in
      let panel = picker()
      panel.beginSheetModal(for: window) { response in
        DispatchQueue.main.async { selected(response == .OK ? panel.url : nil) }
      }
    },
    completion: @escaping (Result<ConnectionSource, Error>) -> Void
  ) {
    func attempt(_ url: URL, prompt: Bool) {
      DispatchQueue.global(qos: .userInitiated).async { [weak host] in
        let result = Result { try read(url) }
        DispatchQueue.main.async {
          guard let host, host.attachedSheet == nil else {
            completion(.failure(CancellationError()))
            return
          }
          if case .failure(let error) = result, let failure = error as? AceFileError {
            if failure == .denied && prompt {
              choose(host) { selected in
                guard let selected else {
                  completion(.failure(CancellationError()))
                  return
                }
                guard selected.path == ConnectionSource.aceURL.path else {
                  completion(.failure(AceFileError.wrongFile))
                  return
                }
                attempt(selected, prompt: false)
              }
              return
            }
            if failure == .missing {
              let installed =
                NSWorkspace.shared.urlForApplication(
                  withBundleIdentifier: "com.sequel-ace.sequel-ace") != nil
              completion(.failure(PierError(failure.message(installed: installed))))
              return
            }
          }
          completion(result)
        }
      }
    }
    attempt(ConnectionSource.aceURL, prompt: true)
  }
}

extension MainWindow {
  private var transferWindow: NSWindow? { connectionManager?.hostWindow ?? window }

  func showTransferMenu(at view: NSView, importsOnly: Bool = false) {
    let menu = NSMenu()
    addTransferItems(to: menu, importsOnly: importsOnly)
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.minY - 3), in: view)
  }

  func addTransferItems(to menu: NSMenu, importsOnly: Bool = false) {
    menu.entry("transfer.ace", "cylinder.split.1x2") { [weak self] in self?.transfer(.localAce) }
    menu.entry("transfer.file", "arrow.down.doc") { [weak self] in self?.transfer(.file) }
    guard !importsOnly else { return }
    menu.entry(
      "transfer.export", "arrow.up.doc", hasSavedProfiles || !directory.folders.folders.isEmpty
    ) {
      [weak self] in self?.transfer(.export)
    }
    menu.addItem(.separator())
    menu.entry("transfer.reveal", "folder") { [weak self] in self?.revealLibrary() }
    menu.entry("transfer.reload", "arrow.clockwise") { [weak self] in
      guard let self, self.canManageConnections else { return }
      RPC.send(["op": "reloadConnections"]) { [weak self] result in
        guard let self else { return }
        do {
          _ = try result.get()
          self.reloadProfiles { [weak self] in
            self?.updateConnectionViews()
            if let issue = self?.directory.issue, !issue.isEmpty {
              notice(L("transfer.fileIssue"), displayError(issue))
            }
          }
        } catch { notice(L("ui.request_failed"), error.localizedDescription) }
      }
    }
  }

  func revealLibrary() {
    if loadingStart { pendingConnection = .revealLibrary } else { directory.reveal() }
  }

  func transfer(_ action: TransferAction) {
    guard canManageConnections else { return }
    if loadingStart {
      pendingConnection = .transfer(action)
      return
    }
    guard let host = transferWindow, host.attachedSheet == nil else { return }
    if connectionManager?.editor?.dirty == true {
      notice(L("transfer.unsaved"))
      return
    }
    if action == .file {
      let panel = Connections.filePanel()
      panel.allowedContentTypes = [.json, .propertyList]
      panel.beginSheetModal(for: host) { [weak self] result in
        guard result == .OK, let url = panel.url else { return }
        DispatchQueue.main.async { self?.prepareTransfer(action, url: url) }
      }
    } else if action == .localAce {
      transferring = true
      LocalAce.load(in: host) { [weak self, weak host] result in
        guard let self else { return }
        self.transferring = false
        guard let host, self.transferWindow === host else { return }
        switch result {
        case .success(let source):
          self.prepareTransfer(action, url: nil, installed: source)
        case .failure(let error):
          self.connectionManager?.replayWhenReady()
          if !(error is CancellationError) {
            notice(L("transfer.noAceTitle"), error.localizedDescription)
          }
        }
      }
    } else {
      prepareTransfer(action, url: nil)
    }
  }

  private func prepareTransfer(
    _ action: TransferAction, url: URL?, installed: ConnectionSource? = nil
  ) {
    guard let host = transferWindow, host.attachedSheet == nil, canManageConnections else { return }
    transferring = true
    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak host] in
      let result = Result { () throws -> (ConnectionSource, Object) in
        let source: ConnectionSource
        switch action {
        case .localAce:
          guard let installed else { throw PierError(L("transfer.invalid")) }
          source = installed
        case .file:
          guard let url else { throw PierError(L("transfer.invalid")) }
          source = try .load(url, installedAce: url.path == ConnectionSource.aceURL.path)
        case .export:
          guard let data = try RPC.call(["op": "exportConnections"]) as? Object else {
            throw PierError(L("transfer.invalid"))
          }
          source = ConnectionSource(document: data.str("document"), title: "SQLPier")
        }
        guard
          let response = try RPC.call([
            "op": "previewConnections", "document": source.document, "exporting": action == .export,
          ]) as? Object,
          response["rows"] is [Object], !response.str("token").isEmpty
        else { throw PierError(L("transfer.invalid")) }
        return (source, response)
      }
      DispatchQueue.main.async { [weak self, weak host] in
        guard let self else { return }
        self.transferring = false
        defer { self.connectionManager?.replayWhenReady() }
        guard let host, self.transferWindow === host, host.attachedSheet == nil else { return }
        do {
          let (source, preview) = try result.get()
          if let editor = self.connectionManager?.editor, editor.dirty || editor.testing { return }
          try self.presentTransfer(
            source, preview: preview, exporting: action == .export, host: host)
        } catch {
          notice(L("transfer.failed"), error.localizedDescription)
        }
      }
    }
  }

  @discardableResult func presentTransfer(
    _ source: ConnectionSource, preview: Object, exporting: Bool, host: NSWindow
  ) throws -> ConnectionTransferSheet {
    let sheet = try ConnectionTransferSheet(
      owner: self, source: source, preview: preview, exporting: exporting)
    #if SQLPIER_UI_TESTS
      if previewFolder != nil && (NSApp.delegate as? App)?.backgroundTests == true {
        sheet.panel.alphaValue = 0
        sheet.panel.ignoresMouseEvents = true
      }
    #endif
    transferring = true
    host.beginSheet(sheet.panel) { [weak self, sheet] _ in
      guard let self else { return }
      self.transferring = false
      let selected = sheet.firstImported
      self.reloadProfiles { [weak self] in self?.updateConnectionViews(select: selected) }
    }
    return sheet
  }
}

/// Rows use stable indices into the exact preview. Filtering never changes the submitted selection.
struct TransferSelection {
  let rows: [Object]
  let paths: [[String]]
  let groups: [[String]]
  private let searchable: [String]
  private(set) var chosen: Set<Int>
  private(set) var visible: [Int]
  private let insertable: Set<Int>
  let candidates: Set<Int>
  let editable: Set<Int>
  private(set) var editExisting = false
  private var matched = Set<Int>()
  var updating: Set<Int> { editExisting ? editable : [] }
  var updateCount: Int { chosen.intersection(updating).count }
  private(set) var syncable = Set<Int>()
  var selectableVisible: [Int] { visible.filter(canSelect) }
  var syncCount: Int { chosen.intersection(syncable).count }

  /// Metadata updates never access Keychain. Missing matches are known before authorization.
  func credentialTargets(_ matches: [Int: AceCredential]) -> (lookups: Set<Int>, unmatched: Int) {
    let eligible = chosen.subtracting(updating)
    let lookups = eligible.intersection(matches.keys)
    return (lookups, matches.isEmpty ? 0 : eligible.count - lookups.count)
  }

  init(_ rows: [Object], layout: FavoriteFolders, exporting: Bool, ace: Bool = false, allowUpdates: Bool = false) {
    self.rows = rows
    let names = Dictionary(uniqueKeysWithValues: layout.folders.map { ($0.id, $0.name) })
    var byFolder = [String: [String]]()
    for row in rows {
      let folder = layout.parent(row.str("id"))
      if !folder.isEmpty, byFolder[folder] == nil {
        byFolder[folder] = (layout.ancestors(folder) + [folder]).compactMap { names[$0] }
      }
    }
    paths = rows.map { byFolder[layout.parent($0.str("id"))] ?? [] }
    groups = Set(
      byFolder.values.flatMap { path in (0..<path.count).map { Array(path.prefix($0 + 1)) } }
    )
    .sorted {
      $0.joined(separator: " / ").localizedStandardCompare($1.joined(separator: " / "))
        == .orderedAscending
    }
    chosen = Set(rows.indices.filter { exporting || !rows[$0].flag("duplicate") })
    insertable = ace && !exporting ? chosen : Set(rows.indices)
    editable = Set(rows.indices.filter { i in
      let row = rows[i]
      guard !exporting, allowUpdates, row.flag("duplicate"), !row.str("updateID").isEmpty,
        !row.str("updateName").isEmpty, let value = row["updateViewRevision"] as? Int,
        row["updateRevision"] is Int, row["updateAccessRevision"] is Int,
        row["updateReadonly"] is Bool, row["updateMCP"] is Bool, row["updateRemember"] is Bool,
        value >= 0, value < Int.max, let fields = row["updateFields"] as? [String] else { return false }
      return !fields.isEmpty && fields.allSatisfy { ["name", "mode", "folder"].contains($0) }
    })
    candidates = Set(
      rows.indices.filter {
        let row = rows[$0]
        return ace && !exporting && row.flag("duplicate") && row.str("passwordState") == "missing"
          && !row.str("targetID").isEmpty && row["targetRevision"] is Int
      })
    visible = Array(rows.indices)
    searchable = rows.map { row in
      (["name", "database", "host", "sqlite", "user", "ssh", "updateName"].map { row.str($0) }
        + (row["databases"] as? [String] ?? []))
        .joined(separator: " ")
    }
  }
  static func preserved(_ actual: Object, against expected: Object) -> Bool {
    guard actual["readonly"] is Bool, actual["mcp"] is Bool, actual["remember"] is Bool,
      let revision = actual["revision"] as? Int, let access = actual["accessRevision"] as? Int else {
      return false
    }
    return revision == expected["updateRevision"] as? Int
      && access == expected["updateAccessRevision"] as? Int
      && actual.flag("readonly") == expected["updateReadonly"] as? Bool
      && actual.flag("remember") == expected["updateRemember"] as? Bool
      && actual.flag("mcp") == expected["updateMCP"] as? Bool
  }

  mutating func filter(_ text: String, under parent: [String]) {
    let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
    visible = rows.indices.filter { index in
      paths[index].starts(with: parent)
        && (keyword.isEmpty || searchable[index].localizedCaseInsensitiveContains(keyword)
          || paths[index].contains { $0.localizedCaseInsensitiveContains(keyword) })
    }
  }
  func canSelect(_ index: Int) -> Bool {
    if editExisting && rows.indices.contains(index) && rows[index].flag("duplicate") {
      return editable.contains(index)
    }
    return insertable.contains(index) || syncable.contains(index)
  }

  /// Switching duplicate actions must never repurpose a previous selection.
  mutating func setUpdateMode(_ on: Bool) {
    guard on != editExisting else { return }
    chosen = chosen.filter { !rows[$0].flag("duplicate") }
    editExisting = on
    syncable = on ? [] : matched
  }

  /// Opt-in selects eligible duplicates in the current filter only. Never turn
  /// a password-only selection into an insertion when switching the option off.
  mutating func setMatches(_ matches: [Int: AceCredential]) {
    chosen.subtract(syncable)
    matched = candidates.intersection(matches.keys)
    syncable = editExisting ? [] : matched
    chosen.formUnion(syncable.intersection(visible))
  }

  mutating func toggle(_ index: Int) {
    guard canSelect(index) else { return }
    if !chosen.insert(index).inserted { chosen.remove(index) }
  }
  mutating func selectVisible(_ on: Bool) {
    if on { chosen.formUnion(selectableVisible) } else { chosen.subtract(visible) }
  }
  mutating func invert() { chosen.formSymmetricDifference(selectableVisible) }
}

/// Materialize the exact operations that may be submitted. A failed lookup
/// can only skip a sync target. It can never create a duplicate connection.
struct TransferBatch {
  var indices = [Int]()
  var sync = [Object]()
  var updates = [Object]()
  var credentials = [Object]()
  var missing = 0

  init(
    selection: TransferSelection, source: ConnectionSource, matches: [Int: AceCredential],
    original: URL?,
    reload: (URL) throws -> ConnectionSource = { try .load($0, installedAce: true) },
    read: (AceCredential) throws -> String? = { try $0.read() }
  ) throws {
    let ordered = selection.chosen.sorted()
    let lookups = selection.credentialTargets(matches).lookups
    if !lookups.isEmpty {
      guard let original else { throw PierError(L("transfer.stale")) }
      let fresh = source.matchedCredentials(from: try reload(original))
      guard lookups.allSatisfy({ fresh[$0] == matches[$0] }) else {
        throw PierError(L("transfer.stale"))
      }
    }
    for index in ordered {
      let row = selection.rows[index]
      if selection.updating.contains(index) {
        updates.append(["index": index, "id": row.str("updateID"),
          "viewRevision": row.num("updateViewRevision")])
        continue
      }
      let update = selection.syncable.contains(index)
      guard !source.isAce || !row.flag("duplicate") || update else {
        throw PierError(L("transfer.stale"))
      }
      if !update { indices.append(index) }
      guard let credential = matches[index], let password = try read(credential), !password.isEmpty
      else {
        if !matches.isEmpty { missing += 1 }
        continue
      }
      credentials.append(["index": index, "password": password])
      if update { sync.append(["index": index, "id": row.str("targetID")]) }
    }
  }
}
