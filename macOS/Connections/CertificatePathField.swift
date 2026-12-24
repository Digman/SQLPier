import AppKit

/// Keep Finder drops on the field even while AppKit is editing its text.
/// A dedicated editor avoids changing drag handling for other inputs in the window.
private final class CertificateTextEditor: NSTextView {
  override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }
}

private final class CertificateCell: NSTextFieldCell {
  private lazy var editor: NSTextView = {
    let editor = CertificateTextEditor()
    editor.isFieldEditor = true
    return editor
  }()

  override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}

final class CertificatePathField: NSTextField {
  var onDrop: ((URL) -> Bool)?

  override class var cellClass: AnyClass? {
    get { CertificateCell.self }
    set {}
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    bezelStyle = .roundedBezel
    placeholderString = L("connection.path")
    lineBreakMode = .byTruncatingMiddle
    registerForDraggedTypes([.fileURL])
  }

  required init?(coder: NSCoder) { fatalError() }

  private func fileURL(from items: [NSPasteboardItem]?) -> URL? {
    guard isEnabled, let items, items.count == 1,
      let value = items[0].string(forType: .fileURL), let url = URL(string: value),
      url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
      url.path.hasPrefix("/"), !url.hasDirectoryPath
    else { return nil }
    return url
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard sender.draggingSourceOperationMask.contains(.copy),
      fileURL(from: sender.draggingPasteboard.pasteboardItems) != nil
    else { return [] }
    return .copy
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    acceptDrop(from: sender.draggingPasteboard.pasteboardItems)
  }

  func acceptDrop(from items: [NSPasteboardItem]?) -> Bool {
    guard let url = fileURL(from: items) else { return false }
    return onDrop?(url) == true
  }
}
