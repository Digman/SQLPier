import AppKit
import UniformTypeIdentifiers

/// Owns a single transient catalog read. A destination is only published
/// after all pages and the release acknowledgement have been received.
final class SchemaExport {
  enum Phase {
    case reading(Int)
    case writing, stopping
  }
  private let reader: CatalogReader
  private let output: AtomicOutput
  private var document: SchemaDocument
  private let progress = Progress(totalUnitCount: 1)
  private var cancelling: Error?
  private var writing = false
  private var finished = false
  var status: ((Phase) -> Void)?
  var completion: ((Result<Void, Error>) -> Void)?

  init(reader: CatalogReader, document: SchemaDocument, output: AtomicOutput) {
    self.reader = reader
    self.document = document
    self.output = output
  }

  func start() {
    let previous = reader.onFinish
    reader.onFinish = { [weak self] cleanupError in
      previous?(cleanupError)
      guard let self, let pending = self.cancelling else { return }
      self.finish(.failure(cleanupError ?? pending))
    }
    reader.start { [weak self] rows, done, error in
      guard let self, self.cancelling == nil, !self.finished else { return }
      do {
        if let error { throw error }
        try self.document.append(rows)
        if done {
          guard self.document.count == self.reader.finalCount else {
            throw PierError(L("schema.incomplete"))
          }
          self.publish()
        } else {
          self.status?(.reading(self.document.count))
        }
      } catch {
        if done { self.finish(.failure(error)) } else { self.stop(error) }
      }
    }
  }

  func cancel() {
    stop(CancellationError())
  }

  private func stop(_ error: Error) {
    guard !finished, cancelling == nil else { return }
    cancelling = error
    status?(.stopping)
    progress.cancel()
    if !writing { reader.cancel() }
  }

  private func publish() {
    writing = true
    status?(.writing)
    DispatchQueue.global(qos: .utility).async { [weak self, document, output, progress] in
      let saved = Result {
        try output.save(progress: progress) { file in
          try document.render(progress: progress) { try file.write(contentsOf: $0) }
        }
      }
      DispatchQueue.main.async { [weak self] in self?.finish(saved) }
    }
  }

  private func finish(_ result: Result<Void, Error>) {
    guard !finished else { return }
    finished = true
    let callback = completion
    completion = nil
    status = nil
    callback?(result)
  }
}

extension Workspace {
  var canExportSchema: Bool {
    guard let current, !database.isEmpty, !current.savingOutput,
      !current.running, !current.pendingStart, current.rowCheck == nil,
      !current.missingReceipt, !current.pageLoading, window?.attachedSheet == nil
    else { return false }
    return owner?.active === self
  }

  func exportSchema() {
    guard canExportSchema, let window, let tab = current else { return }
    let db = database
    let id = profile.str("id")
    let revision = profile.num("revision")
    let chooser = NSSavePanel()
    chooser.allowedContentTypes = [.html]
    chooser.nameFieldStringValue = "SQLPier-Schema.html"
    chooser.message = L("schema.privacy", ["name": db])
    chooser.beginSheetModal(for: window) { [weak self, weak tab, weak window] response in
      guard response == .OK, let url = chooser.url else { return }
      guard let self, let window, let tab, self.current === tab, self.window === window,
        self.canExportSchema, SQL.sameName(self.database, db), self.profile.str("id") == id,
        self.profile.num("revision") == revision
      else {
        notice(L("schema.error"), L("row.stale"))
        return
      }
      do {
        let output = try AtomicOutput(url)
        let lite = self.profile.lite
        let reader = try self.schemaReader(SchemaDocument.sql(lite: lite), database: db, from: tab)
        let task = SchemaExport(
          reader: reader, document: SchemaDocument(database: db, lite: lite), output: output)
        let sheet = SchemaExportSheet(task, database: db)
        tab.schemaExport = sheet
        tab.savingOutput = true
        tab.profilerPane?.refreshToggle()
        sheet.present(on: window, tab: tab)
      } catch {
        notice(L("schema.error"), error.localizedDescription)
      }
    }
  }
}

final class SchemaExportSheet: NSObject {
  private let task: SchemaExport
  private let panel = NSPanel(
    contentRect: NSRect(x: 0, y: 0, width: 430, height: 130),
    styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
  private let message = label(L("schema.preparing"), 12)
  private let bar = NSProgressIndicator()
  private let stop = NSButton(title: L("ui.cancel"), target: nil, action: nil)

  init(_ task: SchemaExport, database: String) {
    self.task = task
    super.init()
    panel.titlebarAppearsTransparent = true
    panel.titleVisibility = .hidden
    panel.title = L("schema.title")
    let title = label(L("schema.title") + " · " + database, InterfaceType.panelTitle, .semibold)
    title.toolTip = database
    title.box(22, 85, 386, 24)
    message.textColor = Design.muted
    message.box(22, 60, 386, 22)
    bar.style = .bar
    bar.isIndeterminate = true
    bar.box(22, 25, 274, 14)
    stop.target = self
    stop.action = #selector(cancel)
    stop.bezelStyle = .rounded
    stop.useLocalKey("\u{1b}")
    DialogActions(width: panel.contentLayoutRect.width, centerY: 32).trailing([(stop, 106)])
    panel.contentView?.add(title, message, bar, stop)
    task.status = { [weak self] state in
      guard let self else { return }
      switch state {
      case .reading(let n): self.message.stringValue = L("schema.read", ["n": String(n)])
      case .writing: self.message.stringValue = L("schema.write")
      case .stopping:
        self.stop.isEnabled = false
        self.message.stringValue = L("file.stopping")
      }
    }
  }

  @objc private func cancel() { task.cancel() }

  func present(on parent: NSWindow, tab: QueryPane) {
    let version = tab.generation
    let request = tab.requestNumber
    parent.beginSheet(panel)
    bar.startAnimation(nil)
    task.completion = { [weak self, weak tab] result in
      guard let self else { return }
      self.bar.stopAnimation(nil)
      self.panel.sheetParent?.endSheet(self.panel)
      tab?.schemaExport = nil
      tab?.savingOutput = false
      tab?.profilerPane?.refreshToggle()
      switch result {
      case .success:
        if let tab, tab.generation == version && tab.requestNumber == request {
          tab.summary.stringValue = L("perf.saved")
          tab.summary.toolTip = tab.summary.stringValue
          tab.summary.textColor = Design.positive
        }
      case .failure(let error):
        if !(error is CancellationError) { notice(L("schema.error"), error.localizedDescription) }
      }
    }
    task.start()
  }
}
