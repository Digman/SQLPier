import AppKit
import UniformTypeIdentifiers

/// Bind a query tab to the exact bytes it opened. Another editor's changes
/// must not be silently discarded by a later Command-S in this tab.
struct SQLDocument {
  private static let limit = 8 << 20
  let url: URL
  let sql: String
  private let bytes: Data

  static func readBytes(
    _ url: URL, limit: Int = 8 << 20,
    sizeError: String = "ui.file_must_be_under_8_mib"
  ) throws -> Data {
    guard url.isFileURL else { throw PierError(L("library.invalidFile")) }
    let props = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard props.isRegularFile == true else { throw PierError(L("library.invalidFile")) }
    guard (props.fileSize ?? 0) < limit else { throw PierError(L(sizeError)) }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var data = Data()
    while let chunk = try file.read(upToCount: limit - data.count), !chunk.isEmpty {
      data.append(chunk)
      if data.count >= limit { throw PierError(L(sizeError)) }
    }
    return data
  }

  private static func encoding(_ data: Data) -> (String.Encoding, Int) {
    if data.starts(with: [0xFF, 0xFE]) { return (.utf16LittleEndian, 2) }
    if data.starts(with: [0xFE, 0xFF]) { return (.utf16BigEndian, 2) }
    return (.utf8, data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0)
  }

  static func open(_ url: URL) throws -> Self {
    let data = try readBytes(url)
    let (format, prefix) = encoding(data)
    guard let text = String(data: data.dropFirst(prefix), encoding: format), !text.utf8.contains(0)
    else { throw PierError(L("library.invalidFile")) }
    return Self(url: url, sql: text, bytes: data)
  }

  /// Passing no original is reserved for a destination explicitly chosen in
  /// the save panel, which handles replacement confirmation.
  static func save(_ text: String, to url: URL, original: Self? = nil) throws -> Self {
    let previous = original?.bytes ?? Data()
    let (format, prefix) = encoding(previous)
    guard url.isFileURL, !text.utf8.contains(0), let encoded = text.data(using: format)
    else { throw PierError(L("library.invalidFile")) }
    let contents = previous.prefix(prefix) + encoded
    guard contents.count < limit else { throw PierError(L("ui.file_must_be_under_8_mib")) }
    if let original {
      guard original.url == url, (try? readBytes(url)) == previous else {
        throw PierError(L("library.diskChanged"))
      }
    }
    try contents.write(to: url, options: .atomic)
    return Self(url: url, sql: text, bytes: contents)
  }
}

extension MainWindow {
  func openSQL() {
    guard active != nil else { return }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    guard panel.runModal() == .OK else { return }
    for url in panel.urls { openSQL(url) }
  }

  func openSQL(_ url: URL) {
    guard let active else { return }
    do {
      let doc = try SQLDocument.open(url)
      active.newTab(sql: doc.sql, title: url.lastPathComponent)
      active.current?.document = doc
      noteRecent(url)
    } catch { notice(L("ui.open_failed"), error.localizedDescription) }
  }

  func insertFile() {
    guard let editor = tab?.editor else { return }
    let panel = NSOpenPanel()
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      editor.insertText(try SQLDocument.open(url).sql, replacementRange: editor.selectedRange())
      noteRecent(url)
    } catch { notice(L("ui.open_failed"), error.localizedDescription) }
  }

  func saveSQL(_ target: QueryPane? = nil, saveAs: Bool = false) {
    guard let t = target ?? tab else { return }
    if target == nil && !saveAs && t.gridEditing.hasEdits {
      t.gridEditing.commit()
      return
    }
    let destination: URL
    if !saveAs, let previous = t.document {
      destination = previous.url
    } else {
      let panel = NSSavePanel()
      panel.nameFieldStringValue = t.document?.url.lastPathComponent ?? "Query.sql"
      panel.directoryURL = t.document?.url.deletingLastPathComponent()
      guard panel.runModal() == .OK, let url = panel.url else { return }
      destination = url
    }
    do {
      t.document = try SQLDocument.save(
        t.editor.string, to: destination, original: saveAs ? nil : t.document)
      t.caption = destination.lastPathComponent
      t.changed = false
      if let ws = t.workspace, ws.current === t { ws.select(ws.index) }
      noteRecent(destination)
    } catch { notice(L("ui.save_failed"), error.localizedDescription) }
  }

  private func noteRecent(_ url: URL) {
    guard previewFolder == nil else { return }
    NSDocumentController.shared.noteNewRecentDocumentURL(url)
    (NSApp.delegate as? App)?.reloadRecentSQL()
  }
}

extension App {
  func reloadRecentSQL() {
    guard let menu = recentSQL else { return }
    menu.removeAllItems()
    guard previewFolder == nil else { return }
    let urls = NSDocumentController.shared.recentDocumentURLs
    let names = Dictionary(grouping: urls, by: \.lastPathComponent)
    for url in urls {
      var title = url.lastPathComponent
      if (names[title]?.count ?? 0) > 1 {
        title += " — " + url.deletingLastPathComponent().lastPathComponent
      }
      let item = CommandItem(title) { [weak self] in self?.current?.openSQL(url) }
      item.toolTip = url.path
      item.available = { [weak self] in self?.current?.active != nil }
      menu.addItem(item)
    }
  }
}
