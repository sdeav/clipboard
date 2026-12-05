import AppKit
import Defaults
import SwiftUI

// Sizes used by the popup. Every value is derived from its 100% baseline,
// so the whole interface grows or shrinks together with the UI scale preference.
nonisolated struct UIMetrics: Equatable, Sendable {
  static let minimumScale = 0.75
  static let maximumScale = 1.5
  static let scaleStep = 0.05

  static let defaultWindowSize = NSSize(width: 900, height: 550)

  static var current: UIMetrics { UIMetrics(scale: Defaults[.uiScale]) }

  let scale: CGFloat

  init(scale: Double) {
    self.scale = CGFloat(Self.clamp(scale))
  }

  static func clamp(_ scale: Double) -> Double {
    guard scale.isFinite else { return 1 }

    return min(max(scale, minimumScale), maximumScale)
  }

  func scaled(_ value: CGFloat) -> CGFloat {
    return (value * scale).rounded()
  }

  var searchFontSize: CGFloat { scaled(26) }
  var searchFieldHeight: CGFloat { scaled(44) }
  var searchIconSize: CGFloat { scaled(20) }

  var titleFontSize: CGFloat { scaled(17) }
  var secondaryFontSize: CGFloat { scaled(13) }
  var previewFontSize: CGFloat { scaled(14) }
  var codeFontSize: CGFloat { scaled(13) }

  var rowHeight: CGFloat { scaled(50) }
  var iconSize: CGFloat { scaled(28) }
  var smallIconSize: CGFloat { scaled(14) }
  var toolbarIconSize: CGFloat { scaled(15) }
  var toolbarButtonSize: CGFloat { scaled(26) }

  var horizontalPadding: CGFloat { scaled(8) }
  var verticalPadding: CGFloat { scaled(8) }
  var rowHorizontalPadding: CGFloat { scaled(12) }
  var rowSpacing: CGFloat { scaled(10) }
  var separatorPadding: CGFloat { scaled(6) }
  // At least this much space separates the popup tabs from the Preferences gear.
  var tabsToPreferencesSpacing: CGFloat { scaled(20) }
  var cornerRadius: CGFloat {
    if #available(macOS 26.0, *) {
      return scaled(10)
    } else {
      return scaled(7)
    }
  }

  var minimumListWidth: CGFloat { scaled(280) }
  var minimumPreviewWidth: CGFloat { scaled(220) }
  var minimumWindowSize: NSSize {
    NSSize(width: minimumListWidth + minimumPreviewWidth, height: scaled(280))
  }

  var titleFont: Font { .system(size: titleFontSize) }
  var secondaryFont: Font { .system(size: secondaryFontSize) }
}

extension EnvironmentValues {
  @Entry var uiMetrics = UIMetrics(scale: 1)
}
