import AppKit
import Defaults
import Testing
@testable import Clipboard

// Idle memory of the whole app after a small session through the real popup window: text and
// screenshot copies, previews browsed in the popup, then 30, 60 and 120 s of inactivity with
// every window closed and the image worker exited. Also the latency of opening the popup. Unlike `EndToEndMemoryTests`, it reports footprint and
// resident memory rather than the live heap, so it is only meaningful in a test host of its own:
//
//   TEST_RUNNER_CLIPBOARD_BENCHMARK=1 xcodebuild test-without-building \
//     -only-testing:ClipboardTests/SharedStateTests/PopupMemoryBenchmark ...
//
// Every checkpoint prints "BENCH|checkpoint|<name>|<pid>|...", so that `footprint` and `vmmap`
// can sample the process from outside while it stays idle.
// The popup is shown off screen, ignoring the mouse and without becoming key, so that it
// neither appears to the user nor takes the keyboard, but is drawn like on screen.
extension SharedStateTests {
  @MainActor
  final class PopupMemoryBenchmark {
    nonisolated static let isEnabled = ProcessInfo.processInfo.environment["CLIPBOARD_BENCHMARK"] == "1"

    let history = History.shared
    let saved: (limit: Int, expiration: HistoryExpiration, types: Set<NSPasteboard.PasteboardType>)

    init() {
      saved = (Defaults[.historyLimit], Defaults[.historyExpiration], Defaults[.enabledPasteboardTypes])
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.enabledPasteboardTypes] = Set(StorageType.all.types)
    }

    deinit {
      let saved = saved
      SharedStateTests.onMainActor {
        Defaults[.historyLimit] = saved.limit
        Defaults[.historyExpiration] = saved.expiration
        Defaults[.enabledPasteboardTypes] = saved.types
      }
    }

    private var panel: FloatingPanel<ContentView> {
      AppState.shared.appDelegate!.panel
    }

    // Like `FloatingPanel.open()` without making the panel key. Returns the time until the
    // popup's first frame is laid out and drawn.
    private func openPopup() -> Duration {
      let panel = panel
      panel.ignoresMouseEvents = true
      let start = ContinuousClock.now
      panel.prepareToOpen()
      panel.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
      panel.orderFrontRegardless()
      panel.isPresented = true
      panel.displayIfNeeded()
      CATransaction.flush()
      return ContinuousClock.now - start
    }

    // Like the app, the hidden popup isn't drawn again: only the run loop goes on.
    private func closePopup() async {
      panel.close()
      for _ in 0..<3 {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(16))
      }
    }

    // Lets SwiftUI apply pending updates and draw them.
    private func render() async {
      for _ in 0..<3 {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(16))
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        CATransaction.flush()
      }
    }

    // Selects rows like arrow keys do, so that the list scrolls and the preview follows, and
    // waits for each image preview to be decoded and drawn.
    private func browse(_ rows: [HistoryItemDecorator]) async {
      for row in rows {
        AppState.shared.navigator.select(item: row)
        await render()
        if row.hasImage {
          _ = await row.asyncGetPreviewImage()
          await render()
        }
      }
    }

    private func checkpoint(_ name: String) async {
      let sample = await ProcessMemory.settled()
      print(String(
        format: "BENCH|checkpoint|%@|%d|footprint %.1f MB|resident %.1f MB|live heap %.1f MB",
        name, getpid(), sample.footprint, sample.resident, sample.referenced
      ))
      fflush(stdout)
    }

    private func report(_ label: String, _ latencies: [Duration]) {
      let milliseconds = latencies.map { Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1e3 }
      let sorted = milliseconds.sorted()
      print(String(
        format: "BENCH|latency|%@|n %d|median %.1f ms|max %.1f ms|first %.1f ms",
        label, sorted.count, sorted[sorted.count / 2], sorted.last ?? 0, milliseconds.first ?? 0
      ))
    }

    @Test(.enabled(if: PopupMemoryBenchmark.isEnabled))
    func idleMemoryAfterUse() async throws {
      try ScreenshotFixtures.prepare(count: 10)
      try await TestStorage.with { storage in
        let capture = SharedStateTests.EndToEndMemoryTests.Capture()
        await checkpoint("launch")

        // A small, representative session: some texts and screenshots copied, then the popup
        // opened a few times to browse them and their previews.
        for index in 0..<50 {
          capture.copy(text: "Copied text \(index) " + String(repeating: "lorem ipsum dolor sit amet ", count: 20))
        }
        for index in 0..<10 {
          try autoreleasepool { capture.copy(png: try ScreenshotFixtures.data(index)) }
        }
        await ImageProcessor.shared.waitUntilIdle()
        #expect(TestStorage.payloadFiles(storage).count == 10)

        if ProcessInfo.processInfo.environment["CLIPBOARD_BENCHMARK_PROFILE"] == "1" {
          print("BENCH|profile|\(getpid())")
          fflush(stdout)
          try? await Task.sleep(for: .seconds(2))
          for _ in 0..<60 {
            _ = openPopup()
            await render()
            await closePopup()
          }
          return
        }
        // Opening once the views were released, and again right after closing.
        var cold: [Duration] = []
        var warm: [Duration] = []
        for round in 0..<6 {
          cold.append(openPopup())
          await render()
          if round == 0 {
            await browse(Array(history.unpinnedItems.prefix(15)))
          }
          await closePopup()
          warm.append(openPopup())
          await render()
          await closePopup()
          panel.removeContent()
          try? await Task.sleep(for: .milliseconds(200))
        }
        report("cold open", cold)
        report("warm open", warm)

        // A last session; then everything is closed and left alone, so that the popup releases
        // its views and the image worker exits on their own.
        _ = openPopup()
        await render()
        await browse(Array(history.unpinnedItems.filter(\.hasImage).prefix(3)))
        await closePopup()
        let idleStart = ContinuousClock.now
        for seconds in [30, 60, 120] {
          let elapsed = ContinuousClock.now - idleStart
          try? await Task.sleep(for: .seconds(seconds) - elapsed)
          await checkpoint("idle \(seconds) s")
        }
        let cpu = await ProcessMemory.idleCPU(over: .seconds(20))
        print(String(format: "BENCH|idle CPU|%.3f %%", cpu))
      }
    }
  }
}


// Memory of the app and its image worker while image history is browsed through the real
// popup: previews stepped through one by one, skipped through quickly like a held arrow key,
// and revisited. The app is sandboxed and cannot read the worker's memory, so phases are
// printed as "BENCH|mark|<phase>|<start>|<end>|<latencies>" with wall clock times, for an
// external sampler of both processes to compute their peaks.
//
//   TEST_RUNNER_CLIPBOARD_BENCHMARK=1 xcodebuild test-without-building \
//     -only-testing:'ClipboardTests/SharedStateTests/PopupMemoryBenchmark/imageBrowsingMemory()' ...
extension SharedStateTests.PopupMemoryBenchmark {
  private func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15
  }

  private func mark(_ phase: String, from start: Date, latencies: [Duration] = []) {
    let sorted = latencies.map(milliseconds).sorted()
    print(String(
      format: "BENCH|mark|%@|%.3f|%.3f|latency median %.0f ms|max %.0f ms|n %ld",
      phase, start.timeIntervalSince1970, Date.now.timeIntervalSince1970,
      sorted.isEmpty ? 0.0 : sorted[sorted.count / 2], sorted.last ?? 0.0, sorted.count
    ))
    fflush(stdout)
  }

  // Waits until the selected row's preview is decoded and drawn.
  private func showPreview(of row: HistoryItemDecorator) async -> Duration {
    let start = ContinuousClock.now
    AppState.shared.navigator.select(item: row)
    await render()
    _ = await row.asyncGetPreviewImage()
    await render()
    return ContinuousClock.now - start
  }

  @Test(.enabled(if: SharedStateTests.PopupMemoryBenchmark.isEnabled))
  func imageBrowsingMemory() async throws {
    let imageCount = 12
    try ScreenshotFixtures.prepare(count: imageCount)
    // CLIPBOARD_BENCHMARK_WINDOW=1600x1000 browses in a large popup with a wide preview.
    let savedLayout = (Defaults[.windowSize], Defaults[.previewWidth])
    defer {
      Defaults[.windowSize] = savedLayout.0
      Defaults[.previewWidth] = savedLayout.1
    }
    if let window = ProcessInfo.processInfo.environment["CLIPBOARD_BENCHMARK_WINDOW"],
       case let sides = window.split(separator: "x").compactMap({ Double($0) }), sides.count == 2 {
      Defaults[.windowSize] = NSSize(width: sides[0], height: sides[1])
      Defaults[.previewWidth] = sides[0] * 0.55
    }
    try await TestStorage.with { _ in
      let capture = SharedStateTests.EndToEndMemoryTests.Capture()
      var start = Date.now
      for index in 0..<30 {
        capture.copy(text: "Copied text \(index) " + String(repeating: "lorem ipsum ", count: 20))
        if index < imageCount {
          try autoreleasepool { capture.copy(png: try ScreenshotFixtures.data(index)) }
        }
      }
      await ImageProcessor.shared.waitUntilIdle()
      mark("capture", from: start)
      // The worker exits once idle after making the thumbnails.
      try? await Task.sleep(for: .seconds(11))

      start = .now
      _ = openPopup()
      await render()
      let rows = history.unpinnedItems.filter(\.hasImage)
      #expect(rows.count == imageCount)
      mark("open", from: start)

      // Each preview shown in turn.
      start = .now
      var latencies: [Duration] = []
      for row in rows {
        latencies.append(await showPreview(of: row))
      }
      mark("step through", from: start, latencies: latencies)

      // A held arrow key: rows selected every 30 ms, only the last preview awaited.
      try? await Task.sleep(for: .seconds(11))
      start = .now
      let clock = ContinuousClock.now
      for row in rows.reversed().dropLast() {
        AppState.shared.navigator.select(item: row)
        await render()
        try? await Task.sleep(for: .milliseconds(30))
      }
      let last = await showPreview(of: rows[0])
      mark("rapid", from: start, latencies: [ContinuousClock.now - clock, last])

      // Previews seen before, once the worker exited.
      try? await Task.sleep(for: .seconds(11))
      start = .now
      latencies = []
      for row in rows {
        latencies.append(await showPreview(of: row))
      }
      mark("revisit", from: start, latencies: latencies)

      start = .now
      await closePopup()
      try? await Task.sleep(for: .seconds(3))
      mark("closed", from: start)
      if ProcessInfo.processInfo.environment["CLIPBOARD_BENCHMARK_HOLD"] == "1" {
        print("BENCH|hold|\(getpid())")
        fflush(stdout)
        try? await Task.sleep(for: .seconds(40))
      }
    }
  }
}
