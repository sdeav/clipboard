import Foundation
import Testing
import Defaults
import Sauce
@testable import Clipboard

@MainActor
struct PreviewLayoutTests {
  @Test("Preview width stays between its minimum and the space left by the list", arguments: [
    (380.0, 900.0, 380.0),
    (100.0, 900.0, 220.0),
    (800.0, 900.0, 620.0),
    (380.0, 450.0, 220.0),
    (Double.nan, 900.0, 620.0)
  ])
  func clampedWidth(proposed: Double, total: Double, expected: Double) {
    let width = PreviewController.clampedWidth(
      CGFloat(proposed),
      totalWidth: CGFloat(total),
      minimumListWidth: 280,
      minimumPreviewWidth: 220
    )
    #expect(width == CGFloat(expected))
  }
}

@MainActor
struct PreviewTextStyleTests {
  @Test("Code is detected", arguments: [
    """
    func greet(name: String) -> String {
      let greeting = "Hello, \\(name)"
      return greeting
    }
    """,
    """
    {
      "name": "clipboard",
      "version": 2,
      "tags": ["clipboard", "macos"]
    }
    """,
    """
    def main():
        for line in sys.stdin:
            print(line.strip())
    """,
    """
    <div class="row">
      <span>Title</span>
    </div>
    """
  ])
  func detectsCode(text: String) {
    #expect(PreviewTextStyle.detect(text) == .code)
  }

  @Test("Prose is not treated as code", arguments: [
    "",
    "A single line of text",
    "let it be",
    """
    Dear team,
    Thanks for the meeting today. I will send the notes tomorrow.
    Best regards
    """,
    """
    Shopping list
    Milk
    Eggs
    Bread
    """
  ])
  func detectsProse(text: String) {
    #expect(PreviewTextStyle.detect(text) == .prose)
  }
}

@MainActor
struct HistoryItemSubtitleTests {
  private let formatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.unitsStyle = .full
    return formatter
  }()

  private let now = Date(timeIntervalSince1970: 1_000_000)

  @Test("Subtitle shows the application and copy time")
  func applicationAndTime() {
    let subtitle = HistoryItemSubtitle.make(
      application: "Safari",
      copiedAt: now.addingTimeInterval(-120),
      now: now,
      formatter: formatter
    )
    #expect(subtitle == "Safari · 2 minutes ago")
  }

  @Test("Subtitle without application shows only the time", arguments: [nil, ""])
  func timeOnly(application: String?) {
    let subtitle = HistoryItemSubtitle.make(
      application: application,
      copiedAt: now.addingTimeInterval(-3 * 3600),
      now: now,
      formatter: formatter
    )
    #expect(subtitle == "3 hours ago")
  }

  @Test("Very recent and future copies read as the past")
  func recentCopies() {
    for offset in [0.0, 30.0] {
      let subtitle = HistoryItemSubtitle.make(
        application: nil,
        copiedAt: now.addingTimeInterval(offset),
        now: now,
        formatter: formatter
      )
      #expect(subtitle.hasSuffix("ago"))
    }
  }
}

@MainActor
struct PopupCleanupTests {
  @Test("⌘Q is recognized as quit")
  func commandQuit() {
    #expect(KeyChord(.q, [.command]) == .quit)
  }

  @Test("Clear history chords are no longer handled by the popup")
  func clearHistoryChordsRemoved() {
    #expect(KeyChord(.delete, [.command, .option]) == .ignored)
    #expect(KeyChord(.delete, [.command, .option, .shift]) == .ignored)
  }

  @Test("⌘, still opens preferences")
  func commandCommaOpensPreferences() {
    #expect(KeyChord(.comma, [.command]) == .openPreferences)
  }
}

extension SharedStateTests {
  @MainActor
  final class PreviewControllerTests {
    let savedVisibility = Defaults[.showPreviewPanel]
    let savedWidth = Defaults[.previewWidth]

    deinit {
      Defaults[.showPreviewPanel] = savedVisibility
      Defaults[.previewWidth] = savedWidth
    }

    @Test("Visibility and width are restored from preferences")
    func restoresFromPreferences() {
      Defaults[.showPreviewPanel] = false
      Defaults[.previewWidth] = 300
      let controller = PreviewController()
      #expect(controller.isVisible == false)
      #expect(controller.width == 300)
    }

    @Test("Toggling and resizing are remembered")
    func persistsChanges() {
      Defaults[.showPreviewPanel] = true
      let controller = PreviewController()
      controller.toggle()
      #expect(controller.isVisible == false)
      #expect(Defaults[.showPreviewPanel] == false)
      controller.toggle()
      #expect(Defaults[.showPreviewPanel] == true)

      controller.width = 420
      #expect(Defaults[.previewWidth] == 420)
    }

    @Test("Visibility follows the Appearance preference")
    func followsPreference() {
      Defaults[.showPreviewPanel] = true
      let controller = PreviewController()
      Defaults[.showPreviewPanel] = false
      #expect(controller.isVisible == false)
      Defaults[.showPreviewPanel] = true
      #expect(controller.isVisible == true)
    }

    @Test("Effective width uses scaled minimums")
    func effectiveWidth() {
      let controller = PreviewController()
      controller.width = 50
      let metrics = UIMetrics(scale: 1.5)
      #expect(controller.effectiveWidth(totalWidth: 1200, metrics: metrics) == metrics.minimumPreviewWidth)
    }
  }
}
