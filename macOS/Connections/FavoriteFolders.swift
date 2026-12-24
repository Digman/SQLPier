import AppKit

/// The library never contains authentication data. The empty ID denotes the root.
struct FavoriteFolders: Codable, Equatable {
  struct Folder: Codable, Equatable {
    let id: String
    var name: String
  }
  var folders: [Folder] = []
  var parents: [String: String] = [:]
  var collapsed: Set<String> = []
  func exists(_ id: String) -> Bool { id.isEmpty || folders.contains { $0.id == id } }
  func parent(_ id: String) -> String { parents[id] ?? "" }
  func ancestors(_ id: String) -> [String] {
    var result = [String]()
    var next = parent(id)
    while !next.isEmpty && !result.contains(next) && next != id {
      result.append(next)
      next = parent(next)
    }
    return result.reversed()
  }
  func name(_ id: String) -> String { folders.first { $0.id == id }?.name ?? L("folder.root") }
  func path(_ id: String) -> String { (ancestors(id) + [id]).map(name).joined(separator: "  /  ") }
  func valid(_ name: String, at parentID: String, except id: String = "") -> Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !folders.contains {
        $0.id != id && parent($0.id) == parentID
          && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
      }
  }
  func accepts(_ id: String, into destination: String) -> Bool {
    guard !id.isEmpty, id != "demo", id != destination, exists(destination),
      !ancestors(destination).contains(id)
    else { return false }
    return !exists(id) || valid(name(id), at: destination, except: id)
  }
  @discardableResult mutating func move(_ id: String, into destination: String) -> Bool {
    guard accepts(id, into: destination) else { return false }
    parents[id] = destination.isEmpty ? nil : destination
    reveal(id)
    return true
  }
  mutating func reveal(_ id: String) { collapsed.subtract(ancestors(id)) }
  mutating func create(_ name: String, under parentID: String) -> String? {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard exists(parentID), valid(clean, at: parentID) else { return nil }
    let id = "folder-" + UUID().uuidString
    folders.append(Folder(id: id, name: clean))
    move(id, into: parentID)
    return id
  }
  mutating func rename(_ id: String, to name: String) -> Bool {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let index = folders.firstIndex(where: { $0.id == id }),
      valid(clean, at: parent(id), except: id)
    else { return false }
    folders[index].name = clean
    return true
  }
  mutating func dissolve(_ id: String) {
    guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
    let up = parent(id)
    folders.remove(at: index)
    for child in parents.keys.filter({ parents[$0] == id }) {
      if let j = folders.firstIndex(where: { $0.id == child }) {
        let base = folders[j].name
        var candidate = base
        var n = 2
        while !valid(candidate, at: up, except: child) {
          candidate = base + " \(n)"
          n += 1
        }
        folders[j].name = candidate
      }
      parents[child] = up.isEmpty ? nil : up
    }
    parents[id] = nil
    collapsed.remove(id)
  }
  static func copyName(for original: String, existing: [String]) -> String {
    let base = L("profiles.copyName", ["name": original])
    var name = base
    var i = 2
    while existing.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
      name = base + " \(i)"
      i += 1
    }
    return name
  }
}

final class FavoriteNode: NSObject {
  let id: String, profile: Object?
  var children = [FavoriteNode]()
  init(_ id: String, profile: Object? = nil) {
    self.id = id
    self.profile = profile
  }
  var group: Bool { profile == nil }
}

extension Connections {
  static let favoriteType = NSPasteboard.PasteboardType("app.sqlpier.connection-node")
  /// Persist only tree structure through the service. Window disclosure is a view preference.
  func organize(_ edit: (inout FavoriteFolders) -> Void) {
    let old = library
    edit(&library)
    guard old != library, previewFolder == nil, let owner else { return }
    if old.collapsed != library.collapsed { owner.directory.collapsed = library.collapsed }
    guard old.folders != library.folders || old.parents != library.parents else { return }
    savingFolders = true
    RPC.send(["op":"setFolders", "before":old.wire, "layout":library.wire]) { [weak self, weak owner] result in
      guard let owner else { return }
      self?.savingFolders = false
      if case .failure(let error) = result {
        self?.library = old
        notice(L("transfer.folderConflict"),error.localizedDescription)
      } else if let self {
        owner.directory.folders = self.library
      }
      owner.reloadProfiles { [weak owner] in owner?.updateConnectionViews() }
    }
  }
  var currentNode: FavoriteNode? {
    table.selectedRow < 0 ? nil : table.item(atRow: table.selectedRow) as? FavoriteNode
  }
  var destination: String {
    guard let node = currentNode else { return pendingFolder }
    return node.group ? node.id : library.parent(node.id)
  }
  func changeFolder(_ id: String? = nil) {
    guard canSwitch() else { return }
    if let id {
      guard currentNode?.id == id, library.exists(id) else { return }
      let row = table.selectedRow
      table.scrollRowToVisible(row)
      guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
      else { return }
      let original = library.name(id)
      let parent = library.parent(id)
      InlineName.begin(in: cell, over: cell.textField, value: original, title: L("folder.rename"),
        validate: { [weak self] value in
          let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
          return self?.library.valid(clean, at: parent, except: id) == true ? nil : L("folder.invalid")
        }) { [weak self] value in
          guard let self, !self.busy, self.currentNode?.id == id, self.library.name(id) == original,
            self.library.parent(id) == parent else { return }
          self.organize { _ = $0.rename(id, to: value) }
          self.search.stringValue = ""
          self.refresh(id)
        }
      return
    }
    let parent = destination
    let input = field("", L("folder.new"))
    input.box(0, 0, 350, 26)
    let dialog = FormDialog(L("folder.new"), parent.isEmpty ? L("folder.root") : library.path(parent),
      confirm: L("database.create"), content: input, symbol: "folder.badge.plus", defaultAction: true)
    dialog.requireText([input])
    while dialog.run() {
      guard !busy, library.exists(parent) else { return }
      var chosen: String?
      organize { chosen = $0.create(input.stringValue, under: parent) }
      if let chosen {
        search.stringValue = ""
        refresh(chosen)
        return
      }
      notice(L("folder.invalid"))
    }
  }
  func removeFolder(_ id: String) {
    guard canSwitch(),
      alert(
        L("folder.remove"), L("folder.promote", ["name": library.name(id)]),
        confirm: L("folder.removeAction"))
    else { return }
    let parent = library.parent(id)
    organize { $0.dissolve(id) }
    search.stringValue = ""
    refresh(parent.isEmpty ? nil : parent)
  }
  func moveNode(_ id: String, to folder: String) -> Bool {
    let known = profiles.contains { $0.str("id") == id }
    guard known || library.exists(id),
      library.accepts(id, into: folder), canSwitch()
    else { return false }
    var moved = false
    organize { moved = $0.move(id, into: folder) }
    if moved {
      search.stringValue = ""
      refresh(id)
    } else {
      notice(L("folder.invalid"))
    }
    return moved
  }
  func moveOptions(_ id: String) -> NSMenuItem {
    let item = NSMenuItem(title: L("folder.move"), action: nil, keyEquivalent: "")
    let menu = NSMenu()
    for key in [""] + library.folders.map(\.id) where library.accepts(id, into: key) {
      let option = CommandItem(library.path(key)) { [weak self] in _ = self?.moveNode(id, to: key) }
      if key == library.parent(id) {
        option.state = .on
        option.available = { false }
      }
      menu.addItem(option)
    }
    item.submenu = menu
    return item
  }
  func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
    (item as? FavoriteNode)?.children.count ?? roots.count
  }
  func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
    ((item as? FavoriteNode)?.children ?? roots)[index]
  }
  func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
    (item as? FavoriteNode)?.group == true
  }
  func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
    guard !busy else { return false }
    return rebuilding || currentNode === (item as? FavoriteNode) || canSwitch()
  }
  func outlineViewSelectionDidChange(_ n: Notification) { if !rebuilding { preview() } }
  func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
    guard let node = item as? FavoriteNode else { return true }
    if let id = currentNode?.id, library.ancestors(id).contains(node.id) {
      guard canSwitch() else { return false }
      table.selectRowIndexes([table.row(forItem: node)], byExtendingSelection: false)
    }
    if !rebuilding && search.stringValue.isEmpty { organize { _ = $0.collapsed.insert(node.id) } }
    return true
  }
  func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
    if !rebuilding, search.stringValue.isEmpty, let node = item as? FavoriteNode {
      organize { _ = $0.collapsed.remove(node.id) }
    }
    return true
  }
  func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any)
    -> NSPasteboardWriting?
  {
    guard let node = item as? FavoriteNode, node.id != "demo", !busy, editor?.dirty != true,
      search.stringValue.isEmpty
    else { return nil }
    let entry = NSPasteboardItem()
    entry.setString(node.id, forType: Self.favoriteType)
    return entry
  }
  func outlineView(
    _ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
    proposedChildIndex index: Int
  ) -> NSDragOperation {
    guard info.draggingSource as? NSOutlineView === table,
      let id = info.draggingPasteboard.string(forType: Self.favoriteType), !busy
    else { return [] }
    let destination = (item as? FavoriteNode)?.id ?? ""
    guard library.accepts(id, into: destination), library.parent(id) != destination else {
      return []
    }
    outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
    return .move
  }
  func outlineView(
    _ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int
  ) -> Bool {
    guard info.draggingSource as? NSOutlineView === table,
      let id = info.draggingPasteboard.string(forType: Self.favoriteType)
    else { return false }
    return moveNode(id, to: (item as? FavoriteNode)?.id ?? "")
  }
}
