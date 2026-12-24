import AppKit

/// A cancellable read-only operation. Never bind it to a database write.
/// A short read need not display a sheet or take keyboard focus at all.
final class ResultRead {
  private let panel = NSPanel(
    contentRect: NSRect(x: 0, y: 0, width: 438, height: 78), styleMask: [.titled],
    backing: .buffered, defer: false)
  private let progress = Progress(totalUnitCount: -1)
  private var finished = false
  private var deliver: (() -> Void)?

  init(_ title: String) {
    let bar = NSProgressIndicator()
    bar.style = .spinning
    bar.controlSize = .small
    bar.box(20, 30, 18, 18)
    bar.startAnimation(nil)
    let text = label(title, 13, .medium)
    text.box(49, 28, 266, 22)
    let stop = Button(L("ui.cancel")) { [weak self] in
      guard let self else { return }
      self.progress.cancel()
      self.panel.sheetParent?.endSheet(self.panel)
    }
    stop.isBordered = true
    stop.bezelStyle = .rounded
    stop.keyEquivalent = "\u{1b}"
    DialogActions(width: panel.contentLayoutRect.width, centerY: 39).trailing([(stop, 99)])
    panel.isReleasedWhenClosed = false
    panel.contentView?.add(bar, text, stop)
  }

  func run<T>(
    in window: NSWindow, work: @escaping (Progress) throws -> T,
    completion: @escaping (Result<T, Error>) -> Void
  ) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self, weak window] in
      guard let self, let window, !self.finished, window.attachedSheet == nil else { return }
      window.beginSheet(self.panel) { _ in self.deliver?() }
    }
    let progress = progress
    DispatchQueue.global(qos: .userInitiated).async { [self, weak window] in
      let result = Result { try work(progress) }
      DispatchQueue.main.async { [self, weak window] in
        finished = true
        guard let window, !progress.isCancelled else { return }
        if panel.sheetParent === window {
          deliver = { completion(result) }
          window.endSheet(panel)
        } else if window.attachedSheet == nil {
          completion(result)
        }
      }
    }
  }
}
