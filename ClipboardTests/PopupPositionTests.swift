import AppKit
import Testing
@testable import Clipboard

@MainActor
struct PopupPositionTests {
  // A 1440×900 visible frame below a 25 pt menu bar.
  let screen = NSRect(x: 0, y: 0, width: 1440, height: 875)
  let size = NSSize(width: 900, height: 550)

  @Test("Top-anchored popup is centered and 25% down the screen")
  func topAnchoredDefault() {
    let origin = PopupPosition.topAnchoredOrigin(size: size, in: screen, verticalPosition: 0.25)
    #expect(origin.x == 270)
    // Top edge sits 25% of the screen height below the top of the visible frame.
    #expect(origin.y + size.height == screen.maxY - screen.height * 0.25)
  }

  @Test("Top-anchored popup at 0% touches the top of the visible frame")
  func topAnchoredAtTop() {
    let origin = PopupPosition.topAnchoredOrigin(size: size, in: screen, verticalPosition: 0)
    #expect(origin.y + size.height == screen.maxY)
  }

  @Test("Top-anchored popup is kept above the bottom of the screen", arguments: [0.6, 0.75, 1.0, 5.0])
  func topAnchoredStaysOnScreen(position: Double) {
    let origin = PopupPosition.topAnchoredOrigin(size: size, in: screen, verticalPosition: position)
    #expect(origin.y == screen.minY)
    #expect(NSRect(origin: origin, size: size).maxY <= screen.maxY)
  }

  @Test("Invalid vertical positions are clamped", arguments: [-1.0, Double.nan])
  func topAnchoredInvalidPosition(position: Double) {
    let origin = PopupPosition.topAnchoredOrigin(size: size, in: screen, verticalPosition: position)
    let frame = NSRect(origin: origin, size: size)
    #expect(screen.contains(frame))
  }

  @Test("Top-anchored popup uses the frame of a secondary screen")
  func topAnchoredOnSecondaryScreen() {
    let secondary = NSRect(x: 1440, y: -200, width: 1920, height: 1055)
    let origin = PopupPosition.topAnchoredOrigin(size: size, in: secondary, verticalPosition: 0.25)
    let frame = NSRect(origin: origin, size: size)
    #expect(frame.midX == secondary.midX)
    #expect(secondary.contains(frame))
  }

  @Test("Constrained keeps windows within the visible frame", arguments: [
    NSPoint(x: -100, y: -100),
    NSPoint(x: 1000, y: 600),
    NSPoint(x: 5000, y: 5000),
    NSPoint(x: 200, y: 100)
  ])
  func constrainedKeepsWindowVisible(origin: NSPoint) {
    let result = PopupPosition.constrained(origin, ofSize: size, to: screen)
    #expect(screen.contains(NSRect(origin: result, size: size)))
  }

  @Test("Constrained leaves windows that already fit untouched")
  func constrainedNoOp() {
    let origin = NSPoint(x: 200, y: 100)
    #expect(PopupPosition.constrained(origin, ofSize: size, to: screen) == origin)
  }

  @Test("Oversized windows are pinned to the top-left of the visible frame")
  func constrainedOversized() {
    let small = NSRect(x: 0, y: 0, width: 800, height: 500)
    let result = PopupPosition.constrained(NSPoint(x: 300, y: -50), ofSize: size, to: small)
    #expect(result.x == small.minX)
    #expect(result.y + size.height == small.maxY)
  }

  @Test("Last position anchors the top middle of the popup")
  func lastPositionOrigin() {
    let origin = PopupPosition.lastPositionOrigin(size: size, in: screen, anchor: NSPoint(x: 0.5, y: 0.8))
    #expect(origin.x + size.width / 2 == screen.width * 0.5)
    #expect(origin.y + size.height == screen.height * 0.8)
  }

  @Test("Fitted size is shrunk to the visible frame")
  func fittedShrinksToScreen() {
    let minimum = NSSize(width: 500, height: 280)
    let tiny = NSRect(x: 0, y: 0, width: 700, height: 400)
    #expect(PopupPosition.fitted(size, minimum: minimum, in: tiny) == NSSize(width: 700, height: 400))
    #expect(PopupPosition.fitted(size, minimum: minimum, in: screen) == size)
    #expect(PopupPosition.fitted(size, minimum: minimum, in: nil) == size)
  }

  @Test("Fitted size honors the minimum size")
  func fittedHonorsMinimum() {
    let minimum = NSSize(width: 500, height: 280)
    let result = PopupPosition.fitted(NSSize(width: 100, height: 100), minimum: minimum, in: screen)
    #expect(result == minimum)
  }

  @Test("Existing positions keep their stored values", arguments: [
    ("cursor", PopupPosition.cursor),
    ("statusItem", .statusItem),
    ("window", .window),
    ("center", .center),
    ("lastPosition", .lastPosition),
    ("screen", .screen)
  ])
  func rawValuesArePreserved(rawValue: String, position: PopupPosition) {
    #expect(PopupPosition(rawValue: rawValue) == position)
  }

  @Test("Screen selection is offered for screen-based positions")
  func screenSelection() {
    #expect(PopupPosition.allCases.filter(\.supportsScreenSelection) == [.screen, .center, .lastPosition])
  }
}
