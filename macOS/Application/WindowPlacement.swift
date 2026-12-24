import AppKit

/// All coordinates are AppKit screen points, including negative display origins.
struct WindowPlacement {
  static let initialSize = NSSize(width: 1250, height: 785)
  private static let step: CGFloat = 24
  let visible: NSRect

  var minimum: NSSize {
    NSSize(width: min(1000, visible.width), height: min(610, visible.height))
  }

  static func screen(for frame: NSRect, among screens: [NSRect]) -> NSRect? {
    var best: NSRect?
    var largest: CGFloat = 0
    for screen in screens {
      let overlap = screen.intersection(frame)
      guard !overlap.isEmpty else { continue }
      let area = overlap.width * overlap.height
      if area > largest {
        best = screen
        largest = area
      }
    }
    return best
  }

  func fit(_ frame: NSRect) -> NSRect {
    let width = min(visible.width, max(minimum.width, frame.width))
    let height = min(visible.height, max(minimum.height, frame.height))
    return NSRect(
      x: min(visible.maxX - width, max(visible.minX, frame.minX)),
      y: min(visible.maxY - height, max(visible.minY, frame.minY)),
      width: width, height: height)
  }

  func restored(_ saved: NSRect?) -> NSRect {
    if let saved, !saved.isEmpty, visible.intersects(saved) { return fit(saved) }
    let frame =
      saved.flatMap { $0.isEmpty ? nil : $0 }
      ?? NSRect(origin: .zero, size: Self.initialSize)
    let size = fit(frame).size
    return NSRect(
      x: (visible.midX - size.width / 2).rounded(),
      y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
  }

  func next(after anchor: NSRect, occupied: [NSRect]) -> NSRect {
    let base = fit(anchor)
    let dx = min(Self.step, visible.width - base.width)
    let dy = min(Self.step, visible.height - base.height)
    var candidate = base.offsetBy(dx: dx, dy: -dy)
    let start = NSRect(
      x: visible.minX, y: visible.maxY - base.height, width: base.width, height: base.height)
    // Wrap at the edge and skip origins already used by another window.
    for _ in 0...occupied.count {
      if !visible.contains(candidate) { candidate = start }
      if !occupied.contains(where: { $0.origin == candidate.origin }) { return candidate }
      candidate = candidate.offsetBy(dx: dx, dy: -dy)
    }
    return fit(candidate)
  }
}

extension MainWindow {
  var normalFrame: NSRect? {
    guard let window, !window.styleMask.contains(.fullScreen), !window.isMiniaturized,
      !window.isZoomed
    else { return previousFrame }
    return window.frame
  }

  func place(_ frame: NSRect, on layout: WindowPlacement) {
    guard let window else { return }
    window.contentMinSize = layout.minimum
    if frame != window.frame { window.setFrame(frame, display: false) }
    previousFrame = frame
  }

  func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
    previousFrame = normalFrame
    return true
  }

  func windowWillEnterFullScreen(_ notification: Notification) { previousFrame = normalFrame }
  func windowWillMiniaturize(_ notification: Notification) { previousFrame = normalFrame }
}

extension App {
  private var activeScreen: NSScreen? {
    NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
  }

  func placeNewWindow(_ controller: MainWindow) {
    let visible = windows.filter {
      $0.window?.isVisible == true && $0.window?.isMiniaturized == false
    }
    let anchor = current ?? visible.first { $0 === lastWorkspace } ?? visible.last
    if let anchor, let frame = anchor.normalFrame, let screen = anchor.window?.screen {
      let layout = WindowPlacement(visible: screen.visibleFrame)
      let others = visible.compactMap { $0.window?.frame }
      controller.place(layout.next(after: frame, occupied: others), on: layout)
      return
    }
    let saved = windows.isEmpty ? savedMainFrame : nil
    let screen = saved.flatMap {
      WindowPlacement.screen(for: $0, among: NSScreen.screens.map(\.visibleFrame))
    }
    guard let rect = screen ?? activeScreen?.visibleFrame else { return }
    let layout = WindowPlacement(visible: rect)
    controller.place(layout.restored(saved), on: layout)
  }

  func rememberWindow(_ controller: MainWindow) {
    guard let frame = controller.normalFrame, !frame.isEmpty else { return }
    savedMainFrame = frame
    if previewFolder == nil {
      Preferences.storage.set(NSStringFromRect(frame), forKey: Self.mainFrameKey)
    }
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    let screens = NSScreen.screens.map(\.visibleFrame)
    for controller in windows {
      guard let window = controller.window, !window.styleMask.contains(.fullScreen),
        !window.isMiniaturized, !window.isZoomed,
        let rect = WindowPlacement.screen(for: window.frame, among: screens)
          ?? activeScreen?.visibleFrame
      else { continue }
      let layout = WindowPlacement(visible: rect)
      controller.place(layout.restored(window.frame), on: layout)
    }
  }
}
