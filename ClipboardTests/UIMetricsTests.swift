import AppKit
import Testing
import Defaults
@testable import Clipboard

@MainActor
struct UIMetricsTests {
  @Test("Baseline sizes at 100%")
  func baselineSizes() {
    let metrics = UIMetrics(scale: 1)
    #expect(metrics.searchFontSize == 26)
    #expect(metrics.titleFontSize == 17)
    #expect(metrics.secondaryFontSize == 13)
    #expect(metrics.rowHeight == 50)
  }

  @Test("Sizes scale proportionally")
  func sizesScaleProportionally() {
    let large = UIMetrics(scale: 1.5)
    #expect(large.searchFontSize == 39)
    #expect(large.titleFontSize == 26)
    #expect(large.rowHeight == 75)
    #expect(large.iconSize == UIMetrics(scale: 1).iconSize * 1.5)

    let small = UIMetrics(scale: 0.75)
    #expect(small.rowHeight == 38)
    #expect(small.searchFontSize == 20)
    #expect(small.horizontalPadding == 6)
  }

  @Test("Scale is clamped to 75%...150%", arguments: [
    (0.1, 0.75), (0.75, 0.75), (1.0, 1.0), (1.25, 1.25), (1.5, 1.5), (3.0, 1.5)
  ])
  func scaleIsClamped(input: Double, expected: Double) {
    #expect(UIMetrics.clamp(input) == expected)
    #expect(UIMetrics(scale: input).scale == CGFloat(expected))
  }

  @Test("Non-finite scale falls back to 100%", arguments: [Double.nan, .infinity, -.infinity])
  func nonFiniteScale(input: Double) {
    #expect(UIMetrics.clamp(input) == 1)
  }

  @Test("Minimum window size fits list and preview")
  func minimumWindowSize() {
    for scale in [0.75, 1.0, 1.5] {
      let metrics = UIMetrics(scale: scale)
      #expect(metrics.minimumWindowSize.width == metrics.minimumListWidth + metrics.minimumPreviewWidth)
      #expect(metrics.minimumWindowSize.width <= UIMetrics.defaultWindowSize.width)
      #expect(metrics.minimumWindowSize.height <= UIMetrics.defaultWindowSize.height)
    }
  }

  @Test("Popup preference defaults")
  func preferenceDefaults() {
    #expect(Defaults.Keys.windowSize.defaultValue == NSSize(width: 900, height: 550))
    #expect(Defaults.Keys.uiScale.defaultValue == 1)
    #expect(Defaults.Keys.popupPosition.defaultValue == .screen)
    #expect(Defaults.Keys.popupVerticalPosition.defaultValue == 0.25)
    #expect(Defaults.Keys.showPreviewPanel.defaultValue == true)
  }
}

extension SharedStateTests {
  @MainActor
  final class UIMetricsPreferenceTests {
    let savedScale = Defaults[.uiScale]

    deinit {
      Defaults[.uiScale] = savedScale
    }

    @Test("Current metrics follow the UI scale preference")
    func currentFollowsPreference() {
      Defaults[.uiScale] = 1.25
      #expect(UIMetrics.current.scale == 1.25)
      #expect(Popup.itemHeight == UIMetrics(scale: 1.25).rowHeight)
      #expect(Popup.horizontalPadding == UIMetrics(scale: 1.25).horizontalPadding)

      Defaults[.uiScale] = 9
      #expect(UIMetrics.current.scale == 1.5)
    }
  }
}
