import Defaults
import Foundation
import Observation

// Controls the preview panel integrated on the right side of the popup.
@Observable
class PreviewController {
  var isVisible: Bool {
    didSet { Defaults[.showPreviewPanel] = isVisible }
  }

  // Preferred width; the effective width is clamped to the available space.
  var width: CGFloat {
    didSet { Defaults[.previewWidth] = width }
  }

  @ObservationIgnored private var visibilityObservation: Defaults.Observation?

  init() {
    isVisible = Defaults[.showPreviewPanel]
    width = Defaults[.previewWidth]

    // Keep in sync with the preference toggled from Appearance settings.
    // KVO fires on the thread that wrote the preference, so hop to the main actor when needed.
    visibilityObservation = Defaults.observe(.showPreviewPanel, options: []) { @Sendable [weak self] change in
      guard let self else { return }

      let newValue = change.newValue
      if Thread.isMainThread {
        MainActor.assumeIsolated { self.syncVisibility(newValue) }
      } else {
        Task { @MainActor in self.syncVisibility(newValue) }
      }
    }
  }

  private func syncVisibility(_ newValue: Bool) {
    guard isVisible != newValue else { return }

    isVisible = newValue
  }

  isolated deinit {
    visibilityObservation?.invalidate()
  }

  func toggle() {
    isVisible.toggle()
  }

  func effectiveWidth(totalWidth: CGFloat, metrics: UIMetrics) -> CGFloat {
    return Self.clampedWidth(
      width,
      totalWidth: totalWidth,
      minimumListWidth: metrics.minimumListWidth,
      minimumPreviewWidth: metrics.minimumPreviewWidth
    )
  }

  // Keeps the preview at least `minimumPreviewWidth` wide while leaving
  // `minimumListWidth` for the list whenever the window is wide enough.
  static func clampedWidth(
    _ proposed: CGFloat,
    totalWidth: CGFloat,
    minimumListWidth: CGFloat,
    minimumPreviewWidth: CGFloat
  ) -> CGFloat {
    let maximum = max(minimumPreviewWidth, totalWidth - minimumListWidth)
    guard proposed.isFinite else { return maximum.rounded() }

    return min(max(proposed, minimumPreviewWidth), maximum).rounded()
  }
}
