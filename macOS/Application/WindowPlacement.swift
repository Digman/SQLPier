import AppKit

/// All coordinates are AppKit screen points, including negative display origins.
struct WindowPlacement {
  struct State: Equatable {
    // 选屏只用实际普通框；首选尺寸可能比当前屏幕还大。
    let normalFrame: NSRect
    let preferredSize: NSSize
    var zoomed: Bool

    init(normalFrame: NSRect, preferredSize: NSSize? = nil, zoomed: Bool) {
      self.normalFrame = normalFrame
      self.preferredSize = preferredSize ?? normalFrame.size
      self.zoomed = zoomed
    }
  }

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

  func restored(_ saved: NSRect?, preferredSize: NSSize? = nil) -> NSRect {
    let previous = saved.flatMap { $0.isEmpty ? nil : $0 }
    let size = preferredSize ?? previous?.size ?? Self.initialSize
    if let previous, visible.intersects(previous) {
      return fit(NSRect(origin: previous.origin, size: size))
    }
    let fitted = fit(NSRect(origin: .zero, size: size)).size
    return NSRect(
      x: (visible.midX - fitted.width / 2).rounded(),
      y: (visible.midY - fitted.height / 2).rounded(), width: fitted.width, height: fitted.height)
  }

  func opening(_ saved: State?) -> State {
    let size = saved?.preferredSize ?? Self.initialSize
    return State(normalFrame: restored(saved?.normalFrame, preferredSize: size), preferredSize: size,
      zoomed: saved?.zoomed ?? true)
  }

  func recording(_ frame: NSRect, previous: State) -> State {
    // 普通窗口恰好被限幅到铺满，不代表用户选择了最大化。
    if !previous.zoomed && frame.size == previous.normalFrame.size {
      return State(normalFrame: frame, preferredSize: previous.preferredSize, zoomed: false)
    }
    if frame == visible {
      return State(normalFrame: previous.normalFrame, preferredSize: previous.preferredSize, zoomed: true)
    }
    return State(normalFrame: frame, zoomed: false)
  }

  func adapted(_ state: State, frame: NSRect, moving: Bool = false) -> State {
    if state.zoomed { return opening(state) }
    // 拖动中按原点放大会使窗口主体退回原屏。只记录 AppKit 的实际矩形，重开时再恢复首选尺寸。
    let moved = State(normalFrame: frame, preferredSize: state.preferredSize, zoomed: false)
    return moving ? moved : opening(moved)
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
  var placement: WindowPlacement.State? {
    guard let window, !window.styleMask.contains(.fullScreen), !window.isMiniaturized
    else { return previousPlacement }
    guard let visible = window.screen?.visibleFrame, let previousPlacement else {
      return .init(normalFrame: window.frame, zoomed: false)
    }
    return WindowPlacement(visible: visible).recording(window.frame, previous: previousPlacement)
  }

  func place(_ state: WindowPlacement.State, on layout: WindowPlacement) {
    guard let window else { return }
    previousPlacement = state
    lastVisibleFrame = layout.visible
    window.contentMinSize = layout.minimum
    let frame = state.zoomed ? layout.visible : state.normalFrame
    if window.frame != frame { window.setFrame(frame, display: false) }
  }

  func adapt(to visible: NSRect, moving: Bool = false) {
    guard let window, let previousPlacement, !window.styleMask.contains(.fullScreen),
      !window.isMiniaturized else { return }
    let layout = WindowPlacement(visible: visible)
    place(layout.adapted(previousPlacement, frame: window.frame, moving: moving), on: layout)
  }

  func windowDidChangeScreen(_ notification: Notification) {
    guard let visible = window?.screen?.visibleFrame, visible != lastVisibleFrame else { return }
    adapt(to: visible, moving: true)
  }

  func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
    guard let state = placement, let visible = window.screen?.visibleFrame else { return true }
    previousPlacement = state
    previousPlacement?.zoomed = newFrame == visible
    // 连续缩放或换屏后，AppKit 有时仍建议恢复首次启动的位置。
    if state.zoomed {
      let normal = state.normalFrame
      if normal != window.frame && normal != newFrame {
        window.setFrame(normal, display: true)
        return false
      }
    }
    return true
  }

  func windowDidEndLiveResize(_ notification: Notification) { previousPlacement = placement }
  func windowWillEnterFullScreen(_ notification: Notification) { previousPlacement = placement }
  func windowWillMiniaturize(_ notification: Notification) { previousPlacement = placement }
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
    if let anchor, let frame = anchor.placement?.normalFrame, let screen = anchor.window?.screen {
      let layout = WindowPlacement(visible: screen.visibleFrame)
      let others = visible.compactMap { $0.window?.frame }
      let next = layout.next(after: frame, occupied: others)
      controller.place(.init(normalFrame: next, zoomed: false), on: layout)
      return
    }
    let saved = windows.isEmpty ? savedMainWindow : nil
    let screen = saved.flatMap {
      WindowPlacement.screen(for: $0.normalFrame, among: NSScreen.screens.map(\.visibleFrame))
    }
    guard let rect = screen ?? activeScreen?.visibleFrame else { return }
    let layout = WindowPlacement(visible: rect)
    controller.place(layout.opening(saved), on: layout)
  }

  func rememberWindow(_ controller: MainWindow) {
    guard let state = controller.placement, !state.normalFrame.isEmpty else { return }
    savedMainWindow = state
    if previewFolder == nil {
      Preferences.storage.set(NSStringFromRect(state.normalFrame), forKey: Self.mainFrameKey)
      Preferences.storage.set(NSStringFromSize(state.preferredSize), forKey: Self.mainSizeKey)
      Preferences.storage.set(state.zoomed, forKey: Self.mainZoomKey)
    }
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    let screens = NSScreen.screens.map(\.visibleFrame)
    for controller in windows {
      guard let window = controller.window,
        let rect = WindowPlacement.screen(for: window.frame, among: screens)
          ?? activeScreen?.visibleFrame
      else { continue }
      controller.adapt(to: rect)
    }
  }
}
