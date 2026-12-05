import AppKit
import Defaults
import Testing
@testable import Clipboard

// The popup's views are made when it opens and released a while after it closes, so that the
// app idles without them. The panel is shown off screen and never made key, so that it neither
// appears to the user nor takes the keyboard.
extension SharedStateTests {
  @MainActor
  final class PopupLifecycleTests {
    let history = History.shared

    private var panel: FloatingPanel<ContentView> {
      AppState.shared.appDelegate!.panel
    }

    // Like `FloatingPanel.open()`, with the notification of becoming key posted instead.
    private func open() async {
      panel.prepareToOpen()
      panel.ignoresMouseEvents = true
      panel.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
      panel.orderFrontRegardless()
      panel.isPresented = true
      NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
      await runLoop()
    }

    private func runLoop() async {
      for _ in 0..<5 {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        panel.contentView?.layoutSubtreeIfNeeded()
      }
    }

    @Test("Views are made on opening and released after closing")
    func viewsAreReleasedAfterClosing() async throws {
      try await TestStorage.with { _ in
        for index in 0..<3 {
          _ = history.add(TestStorage.text("Popup item \(index)"))
        }
        panel.close()
        panel.removeContent()
        #expect(!panel.hasContent)

        await open()
        #expect(panel.hasContent)
        // Becoming active selects the first item, also with views made just now.
        #expect(AppState.shared.navigator.leadHistoryItem != nil)
        #expect(AppState.shared.navigator.leadHistoryItem === history.firstListItem)
        weak var hostingView = panel.contentView

        panel.close()
        await runLoop()
        // Kept for a moment, in case the popup opens again right away.
        #expect(panel.hasContent)
        #expect(hostingView != nil)

        // Opening again within that moment reuses them.
        await open()
        #expect(panel.contentView === hostingView)
        panel.close()
        await runLoop()

        panel.removeContent()
        await runLoop()
        #expect(!panel.hasContent)
        #expect(hostingView == nil)
      }
    }

    @Test("Opening again doesn't load the history again")
    func historyIsLoadedOnce() async throws {
      try await TestStorage.with { _ in
        #expect(history.isLoaded)
        let item = history.add(TestStorage.text("Loaded once"))
        await open()
        panel.close()
        await runLoop()
        panel.removeContent()
        await open()
        // A new load would have made new decorators.
        #expect(history.unpinnedItems.contains { $0 === item })
        panel.close()
        await runLoop()
        panel.removeContent()
      }
    }

    @Test("Modifier flags stop monitoring events when released")
    func modifierFlagsAreReleased() {
      weak var released: ModifierFlags?
      autoreleasepool {
        let flags = ModifierFlags()
        released = flags
      }
      #expect(released == nil)
    }

    // Like closing it by keyboard or clicking elsewhere, after which it resigns key.
    private func closeAsUserDoes() {
      panel.close()
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
    }

    // Runs the run loop until `condition` holds, at most `timeout`.
    private func runLoop(until timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
      let deadline = ContinuousClock.now + timeout
      while !condition(), ContinuousClock.now < deadline {
        await runLoop()
      }
    }

    @Test("A screenshot copied while the popup is closed shows its thumbnail and title once it opens")
    func thumbnailOfScreenshotCopiedWhileClosed() async throws {
      try await TestStorage.with { _ in
        let savedWorker = ImageProcessor.shared.worker
        defer { ImageProcessor.shared.worker = savedWorker }
        ImageProcessor.shared.worker = XPCImageWorker()
        ThumbnailCache.shared.removeAll()
        _ = history.add(TestStorage.text("Before the screenshot"))
        // Opened and closed, so that the views are kept while the screenshot is copied.
        await open()
        closeAsUserDoes()
        await runLoop()
        #expect(panel.hasContent)

        let capture = EndToEndMemoryTests.Capture()
        capture.copy(png: ScreenshotImages.png(width: 2_400, height: 1_600, seed: 41))
        let row = try #require(history.latestItem)
        let title = row.title
        #expect(title.hasPrefix("Screenshot 20"))
        // Made right after the copy, while the popup is closed, but not decoded for it.
        await ImageProcessor.shared.waitUntilIdle()
        await runLoop()
        #expect(row.item.thumbnailFileName?.isEmpty == false)
        #expect(row.thumbnailImage == nil)

        await open()
        await runLoop { row.thumbnailImage != nil }
        #expect(row.thumbnailImage != nil)
        #expect(row.title == title)
        #expect(row.item.title == title)
        #expect(row.subtitle.hasPrefix("2400×1600"))
        closeAsUserDoes()
        await runLoop()
      }
    }

    @Test("The preview released by closing the popup loads again when it opens")
    func previewLoadsAfterReopening() async throws {
      try await TestStorage.with { _ in
        let savedWorker = ImageProcessor.shared.worker
        let savedVisibility = Defaults[.showPreviewPanel]
        defer {
          ImageProcessor.shared.worker = savedWorker
          Defaults[.showPreviewPanel] = savedVisibility
        }
        ImageProcessor.shared.worker = XPCImageWorker()
        Defaults[.showPreviewPanel] = true
        let capture = EndToEndMemoryTests.Capture()
        capture.copy(png: ScreenshotImages.png(width: 2_400, height: 1_600, seed: 42))
        await ImageProcessor.shared.waitUntilIdle()
        let row = try #require(history.latestItem)

        await open()
        #expect(AppState.shared.navigator.leadHistoryItem === row)
        await runLoop { row.previewImage != nil }
        #expect(row.previewImage != nil)

        closeAsUserDoes()
        await runLoop()
        #expect(row.previewImage == nil)
        #expect(panel.hasContent)

        // The views kept from before show the item again, and load its preview.
        await open()
        #expect(AppState.shared.navigator.leadHistoryItem === row)
        await runLoop { row.previewImage != nil }
        #expect(row.previewImage != nil)
        closeAsUserDoes()
        await runLoop()
        #expect(row.previewImage == nil)
      }
    }
  }
}
