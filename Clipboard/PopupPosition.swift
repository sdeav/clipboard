import AppKit.NSEvent
import Defaults
import Foundation

enum PopupPosition: String, CaseIterable, Identifiable, CustomStringConvertible, Defaults.Serializable {
  // Horizontally centered with the top edge at a configurable distance from the top of the screen.
  case screen
  case cursor
  case statusItem
  case window
  case center
  case lastPosition

  var id: Self { self }

  var description: String {
    switch self {
    case .screen:
      return NSLocalizedString("PopupAtScreen", tableName: "AppearanceSettings", comment: "")
    case .cursor:
      return NSLocalizedString("PopupAtCursor", tableName: "AppearanceSettings", comment: "")
    case .statusItem:
      return NSLocalizedString("PopupAtMenuBarIcon", tableName: "AppearanceSettings", comment: "")
    case .window:
      return NSLocalizedString("PopupAtWindowCenter", tableName: "AppearanceSettings", comment: "")
    case .center:
      return NSLocalizedString("PopupAtScreenCenter", tableName: "AppearanceSettings", comment: "")
    case .lastPosition:
      return NSLocalizedString("PopupAtLastPosition", tableName: "AppearanceSettings", comment: "")
    }
  }

  // Positions that honor the screen chosen in preferences.
  var supportsScreenSelection: Bool {
    switch self {
    case .screen, .center, .lastPosition:
      return true
    default:
      return false
    }
  }

  // The screen the popup will be shown on.
  func screen(statusBarButton: NSStatusBarButton?) -> NSScreen? {
    switch self {
    case .screen, .center, .lastPosition:
      return NSScreen.forPopup
    case .window:
      if let frame = NSWorkspace.shared.frontmostApplication?.windowFrame {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) } ?? NSScreen.main
      }
    case .statusItem:
      if let screen = statusBarButton?.window?.screen {
        return screen
      }
    case .cursor:
      break
    }

    let mouseLocation = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main
  }

  func origin(size: NSSize, statusBarButton: NSStatusBarButton?) -> NSPoint {
    let screenFrame = screen(statusBarButton: statusBarButton)?.visibleFrame
    let origin = unconstrainedOrigin(size: size, statusBarButton: statusBarButton, screenFrame: screenFrame)

    guard let screenFrame else {
      return origin
    }

    return Self.constrained(origin, ofSize: size, to: screenFrame)
  }

  private func unconstrainedOrigin(
    size: NSSize,
    statusBarButton: NSStatusBarButton?,
    screenFrame: NSRect?
  ) -> NSPoint {
    switch self {
    case .screen:
      if let screenFrame {
        return Self.topAnchoredOrigin(
          size: size,
          in: screenFrame,
          verticalPosition: Defaults[.popupVerticalPosition]
        )
      }
    case .center:
      if let screenFrame {
        return NSRect.centered(ofSize: size, in: screenFrame).origin
      }
    case .window:
      if let frame = NSWorkspace.shared.frontmostApplication?.windowFrame {
        return NSRect.centered(ofSize: size, in: frame).origin
      }
    case .statusItem:
      if let statusBarButton {
        let rectInWindow = statusBarButton.convert(statusBarButton.bounds, to: nil)
        if let screenRect = statusBarButton.window?.convertToScreen(rectInWindow) {
          return NSPoint(x: screenRect.minX, y: screenRect.minY - size.height)
        }
      }
    case .lastPosition:
      if let screenFrame {
        return Self.lastPositionOrigin(size: size, in: screenFrame, anchor: Defaults[.windowPosition])
      }
    case .cursor:
      break
    }

    let mouseLocation = NSEvent.mouseLocation
    return NSPoint(x: mouseLocation.x, y: mouseLocation.y - size.height)
  }

  // Horizontally centered; the top edge is `verticalPosition` (0...1) of the
  // screen height below the top of the visible frame.
  static func topAnchoredOrigin(size: NSSize, in frame: NSRect, verticalPosition: Double) -> NSPoint {
    let fraction = verticalPosition.isFinite ? min(max(verticalPosition, 0), 1) : 0.25
    let top = frame.maxY - frame.height * fraction
    let origin = NSPoint(x: frame.midX - size.width / 2, y: top - size.height)
    return constrained(origin, ofSize: size, to: frame)
  }

  // The anchor is the top middle of the popup relative to the visible frame.
  static func lastPositionOrigin(size: NSSize, in frame: NSRect, anchor: NSPoint) -> NSPoint {
    let anchorX = frame.minX + frame.width * anchor.x
    let anchorY = frame.minY + frame.height * anchor.y
    return NSPoint(x: anchorX - size.width / 2, y: anchorY - size.height)
  }

  // Keeps the window inside the visible frame so it doesn't spill over to an
  // adjacent screen or under the menu bar / Dock. Oversized windows are pinned
  // to the top-left corner of the frame.
  static func constrained(_ origin: NSPoint, ofSize size: NSSize, to frame: NSRect) -> NSPoint {
    return NSPoint(
      x: max(min(origin.x, frame.maxX - size.width), frame.minX),
      y: min(max(origin.y, frame.minY), frame.maxY - size.height)
    )
  }

  // Shrinks the size to fit the visible frame while honoring the minimum size when possible.
  static func fitted(_ size: NSSize, minimum: NSSize, in frame: NSRect?) -> NSSize {
    var width = max(size.width, minimum.width)
    var height = max(size.height, minimum.height)
    if let frame {
      width = min(width, frame.width)
      height = min(height, frame.height)
    }
    return NSSize(width: width.rounded(), height: height.rounded())
  }
}
