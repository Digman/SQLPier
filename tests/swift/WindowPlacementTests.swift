import AppKit
import XCTest

@testable import SQLPier

final class WindowPlacementTests: XCTestCase {
  let main = NSRect(x: 0, y: 56, width: 1728, height: 1028)
  let left = NSRect(x: -1920, y: 308, width: 1920, height: 1050)
  let right = NSRect(x: 1728, y: -160, width: 1920, height: 1080)

  func testFirstWindowZoomsFromCenteredNormalFrameOnEachDisplay() {
    for screen in [main, left, right] {
      let state = WindowPlacement(visible: screen).opening(nil)
      XCTAssertTrue(state.zoomed)
      let frame = state.normalFrame
      XCTAssertEqual(frame.size, WindowPlacement.initialSize)
      XCTAssertEqual(frame.midX, screen.midX, accuracy: 0.5)
      XCTAssertEqual(frame.midY, screen.midY, accuracy: 0.5)
      XCTAssertTrue(screen.contains(frame))
    }
  }

  func testOpeningKeepsManualSizeAndZoomAcrossDisplays() {
    let layout = WindowPlacement(visible: main)
    for gap in [10, 34] {
      var frame = main
      frame.origin.y += CGFloat(gap)
      frame.size.height -= CGFloat(gap)
      let manual = WindowPlacement.State(normalFrame: frame, zoomed: false)
      XCTAssertEqual(layout.opening(manual), manual)
    }
    let zoomed = WindowPlacement.State(normalFrame: left.insetBy(dx: 320, dy: 160), zoomed: true)
    XCTAssertEqual(WindowPlacement(visible: left).opening(zoomed), zoomed)
    let moved = layout.opening(zoomed)
    XCTAssertTrue(moved.zoomed)
    XCTAssertEqual(moved.normalFrame.size, zoomed.normalFrame.size)
    XCTAssertTrue(main.contains(moved.normalFrame))
  }

  func testZoomedRoundTripThroughShortDisplayPreservesNormalHeight() {
    let large = WindowPlacement(visible: main)
    let short = WindowPlacement(visible: NSRect(x: main.maxX, y: 0, width: 1440, height: 720))
    let first = large.opening(nil)
    let moved = short.adapted(first, frame: short.visible, moving: true)
    XCTAssertEqual(moved.normalFrame.height, 720)
    XCTAssertTrue(short.visible.contains(moved.normalFrame))
    let saved = short.recording(short.visible, previous: moved)
    XCTAssertTrue(saved.zoomed)
    XCTAssertEqual(saved.preferredSize, NSSize(width: 1250, height: 785))
    XCTAssertEqual(large.adapted(saved, frame: short.visible, moving: true), first)
  }

  func testFittedNormalWindowDoesNotBecomeZoomed() {
    let small = WindowPlacement(visible: NSRect(x: 0, y: 0, width: 1280, height: 720))
    let large = WindowPlacement(visible: main)
    let original = NSRect(x: 80, y: 100, width: 1400, height: 900)
    let manual = WindowPlacement.State(normalFrame: original, zoomed: false)
    let opened = small.opening(manual)
    let displayed = small.fit(opened.normalFrame)
    XCTAssertEqual(displayed, small.visible)
    let saved = small.recording(displayed, previous: opened)
    XCTAssertFalse(saved.zoomed)
    let reopened = large.opening(saved)
    XCTAssertEqual(reopened.normalFrame.size, original.size)
    XCTAssertFalse(reopened.zoomed)
    let clipped = small.adapted(manual, frame: small.visible)
    XCTAssertEqual(large.adapted(clipped, frame: small.visible), reopened)
    let zoomed = small.opening(.init(normalFrame: original, zoomed: true))
    XCTAssertTrue(small.recording(displayed, previous: zoomed).zoomed)
    let resized = displayed.insetBy(dx: 40, dy: 30)
    XCTAssertEqual(small.recording(resized, previous: zoomed), .init(normalFrame: resized, zoomed: false))
  }

  func testNarrowLeftDisplayDoesNotClaimSpaceOnTheRight() {
    let narrow = WindowPlacement(visible: NSRect(x: -1152, y: 0, width: 1152, height: 720))
    let first = narrow.opening(nil)
    XCTAssertEqual(first.normalFrame, narrow.visible)
    XCTAssertEqual(first.preferredSize, WindowPlacement.initialSize)
    let moved = WindowPlacement(visible: main).adapted(first, frame: main, moving: true)
    XCTAssertEqual(moved.normalFrame.origin, NSPoint(x: 239, y: 178))

    let small = WindowPlacement(visible: NSRect(x: -1280, y: 0, width: 1280, height: 720))
    let wide = NSRect(x: 0, y: 0, width: 2560, height: 1400)
    let preferred = wide.insetBy(dx: 80, dy: 50)
    for zoomed in [true, false] {
      let start = WindowPlacement.State(normalFrame: preferred, zoomed: zoomed)
      let opened = small.adapted(start, frame: small.visible)
      let saved = small.recording(small.visible, previous: opened)
      XCTAssertEqual(saved.preferredSize, preferred.size)
      XCTAssertEqual(saved.zoomed, zoomed)
      XCTAssertEqual(WindowPlacement.screen(for: saved.normalFrame, among: [wide, small.visible]), small.visible)
      XCTAssertEqual(small.opening(saved), saved)
    }
  }

  func testMovingAcrossSeamDoesNotResizeBackOntoThePreviousScreen() {
    let wide = WindowPlacement(visible: NSRect(x: -1920, y: 0, width: 1920, height: 1080))
    let small = WindowPlacement(visible: NSRect(x: 0, y: 0, width: 1280, height: 720))
    let preferred = NSRect(x: 0, y: 30, width: 1600, height: 660)
    let original = small.opening(.init(normalFrame: preferred, zoomed: false))
    let dragged = original.normalFrame.offsetBy(dx: -700, dy: 0)
    let screens = [small.visible, wide.visible]
    XCTAssertEqual(WindowPlacement.screen(for: dragged, among: screens), wide.visible)
    let moved = wide.adapted(original, frame: dragged, moving: true)
    XCTAssertEqual(moved.normalFrame, dragged)
    let saved = wide.recording(dragged, previous: moved)
    XCTAssertEqual(WindowPlacement.screen(for: saved.normalFrame, among: screens), wide.visible)
    XCTAssertEqual(wide.opening(saved).normalFrame.size, preferred.size)
    XCTAssertTrue(wide.visible.contains(wide.opening(saved).normalFrame))
  }

  func testRestoreKeepsSizeAndChoosesLargestOverlap() {
    let frame = NSRect(x: -850, y: 400, width: 1100, height: 650)
    let screens = [main, left, right]
    XCTAssertEqual(WindowPlacement.screen(for: frame, among: screens), left)
    let restored = WindowPlacement(visible: left).restored(frame)
    XCTAssertEqual(restored, NSRect(x: -1100, y: 400, width: 1100, height: 650))
    XCTAssertEqual(WindowPlacement(visible: left).restored(restored), restored)
    XCTAssertEqual(WindowPlacement.screen(for: restored, among: screens), left)
  }

  func testDisconnectedDisplayCentersOnRemainingScreen() {
    let saved = NSRect(x: 2300, y: -12, width: 1040, height: 700)
    XCTAssertNil(WindowPlacement.screen(for: saved, among: [main, left]))
    let layout = WindowPlacement(visible: main)
    let restored = layout.restored(saved)
    XCTAssertEqual(restored.midX, main.midX)
    XCTAssertEqual(restored.midY, main.midY)
    XCTAssertEqual(restored.size, saved.size)
    XCTAssertEqual(layout.restored(.zero), layout.restored(nil))
  }

  func testCascadeMovesDownRightAndAvoidsOverlappingOrigins() {
    let layout = WindowPlacement(visible: right)
    let first = layout.restored(nil)
    let second = layout.next(after: first, occupied: [first])
    XCTAssertEqual(second, first.offsetBy(dx: 24, dy: -24))
    let third = layout.next(after: first, occupied: [first, second])
    XCTAssertEqual(third, second.offsetBy(dx: 24, dy: -24))
    XCTAssertTrue(right.contains(third))
  }

  func testCascadeWrapsAtBothEdgesWithoutChangingDisplays() {
    let layout = WindowPlacement(visible: left)
    let rect = layout.restored(nil)
    let first = NSRect(
      x: left.minX, y: left.maxY - rect.height, width: rect.width, height: rect.height)
    for edge in [
      NSPoint(x: left.maxX - rect.width, y: rect.minY),
      NSPoint(x: rect.minX, y: left.minY),
    ] {
      let anchor = NSRect(origin: edge, size: rect.size)
      XCTAssertEqual(layout.next(after: anchor, occupied: [anchor]), first)
      XCTAssertEqual(
        layout.next(after: anchor, occupied: [first, anchor]), first.offsetBy(dx: 24, dy: -24))
    }
  }

  func testSmallScreensAndResolutionChanges() {
    let small = NSRect(x: 110, y: 42, width: 950, height: 558)
    let layout = WindowPlacement(visible: small)
    XCTAssertEqual(layout.restored(nil), small)
    XCTAssertEqual(layout.next(after: small, occupied: [small]), small)
    XCTAssertEqual(layout.minimum, small.size)
    let large = WindowPlacement(visible: main)
    XCTAssertEqual(large.restored(small).size, NSSize(width: 1000, height: 610))
    XCTAssertEqual(large.restored(main.insetBy(dx: -50, dy: -100)), main)
  }

  func testCascadeWhenOnlyOneAxisHasRoom() {
    let layout = WindowPlacement(visible: main)
    var frame = main
    frame.size.height -= 120
    let wrapped = layout.next(after: frame, occupied: [frame])
    XCTAssertEqual(wrapped.maxY, main.maxY)
    XCTAssertTrue(main.contains(wrapped))
    frame.origin.y = main.minY + 60
    XCTAssertEqual(layout.next(after: frame, occupied: [frame]), frame.offsetBy(dx: 0, dy: -24))
    frame = main
    frame.size.width -= 120
    XCTAssertEqual(layout.next(after: frame, occupied: [frame]), frame.offsetBy(dx: 24, dy: 0))
  }
}
