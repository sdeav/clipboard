import AppKit
import Defaults
import Foundation
import Testing
@testable import Clipboard

// Memory the process uses while repeating what the app does all day: capturing text and
// high-resolution screenshots, searching and previewing. Every scenario works on an on-disk
// store, like the app, and measures after the operations have settled, so that only what
// stays retained is counted. Measurements are printed as
// "MEM|<scenario>|<metric>|<megabytes>" lines.
//
// - footprint: `phys_footprint`, the "Memory" column of Activity Monitor. Dirty memory the
//   process owns, including compressed and swapped pages. The regression checks use it.
// - resident: `resident_size`, the "Real Memory" column. Includes clean, shared pages such as
//   mapped frameworks and the database file, which the system can reclaim at any time.
enum MemoryProbe {
  struct Sample {
    var footprint: Int64
    var resident: Int64

    static func - (lhs: Sample, rhs: Sample) -> Sample {
      Sample(footprint: lhs.footprint - rhs.footprint, resident: lhs.resident - rhs.resident)
    }
  }

  static func sample() -> Sample {
    var info = task_vm_info_data_t()
    var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
      }
    }
    guard result == KERN_SUCCESS else { return Sample(footprint: 0, resident: 0) }

    return Sample(footprint: Int64(info.phys_footprint), resident: Int64(info.resident_size))
  }

  // Lets pending main actor work and autoreleased objects go, and hands freed malloc pages
  // back to the system, so that the sample shows what is still referenced.
  @MainActor
  static func settled() async -> Sample {
    for _ in 0..<3 {
      autoreleasepool {}
      try? await Task.sleep(for: .milliseconds(50))
      await Task.yield()
    }
    malloc_zone_pressure_relief(nil, 0)
    return sample()
  }

  static func megabytes(_ bytes: Int64) -> Double {
    Double(bytes) / 1_048_576
  }

  static func report(_ scenario: String, _ metric: String, _ sample: Sample) {
    print("MEM|\(scenario)|\(metric) footprint|\(String(format: "%.1f", megabytes(sample.footprint)))")
    print("MEM|\(scenario)|\(metric) resident|\(String(format: "%.1f", megabytes(sample.resident)))")
  }

  // Draws the image into an offscreen bitmap at the given scale, as a view would display it.
  static func render(_ image: NSImage, scale: CGFloat = 2) {
    autoreleasepool {
      let width = max(Int(image.size.width * scale), 1)
      let height = max(Int(image.size.height * scale), 1)
      guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
      ), let context = NSGraphicsContext(bitmapImageRep: rep) else { return }

      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      image.draw(in: NSRect(x: 0, y: 0, width: image.size.width, height: image.size.height))
      NSGraphicsContext.restoreGraphicsState()
    }
  }

  // A PNG with the pixel dimensions of a Retina screenshot. Gradients and a seeded pattern
  // keep it compressible like a real screenshot while making every variant unique.
  static func screenshotPNG(width: Int = 5_030, height: Int = 3_080, variant: Int) -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let gradient = CGGradient(
      colorsSpace: colorSpace,
      colors: [
        CGColor(red: 0.1, green: 0.2, blue: CGFloat(variant % 10) / 10, alpha: 1),
        CGColor(red: 0.9, green: 0.8, blue: 0.3, alpha: 1)
      ] as CFArray,
      locations: [0, 1]
    )!
    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
    var seed = UInt64(variant + 1) &* 6_364_136_223_846_793_005
    for _ in 0..<60 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let x = CGFloat(seed % UInt64(width))
      let y = CGFloat((seed >> 20) % UInt64(height))
      context.setFillColor(CGColor(gray: CGFloat(seed % 255) / 255, alpha: 1))
      context.fill(CGRect(x: x, y: y, width: 180, height: 24))
    }
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    rep.size = NSSize(width: width / 2, height: height / 2)
    return rep.representation(using: .png, properties: [:])!
  }
}

extension SharedStateTests {
  // Each scenario uses its own on-disk store.
  @MainActor
  final class MemoryRegressionTests {
    let savedLimit = Defaults[.historyLimit]
    let savedExpiration = Defaults[.historyExpiration]
    let savedSortBy = Defaults[.sortBy]
    let savedSearchMode = Defaults[.searchMode]
    let history = History.shared

    init() {
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.sortBy] = .lastCopiedAt
      Defaults[.searchMode] = .exact
    }

    deinit {
      Defaults[.historyLimit] = savedLimit
      Defaults[.historyExpiration] = savedExpiration
      Defaults[.sortBy] = savedSortBy
      Defaults[.searchMode] = savedSearchMode
    }

    private static var simulatedChangeCount = 1_000_000_000

    private func withTemporaryStore(_ body: @MainActor () async throws -> Void) async throws {
      await ImageProcessor.shared.waitUntilIdle()
      let previous = Storage.shared
      let pinOrder = Defaults[.pinOrder]
      previous.saveIfNeeded()
      let directory = FileManager.default.temporaryDirectory.appending(path: "MemoryRegressionTests-\(UUID().uuidString)")
      let storage = Storage(directory: directory, migratingLegacyStore: false)
      defer { try? FileManager.default.removeItem(at: directory) }

      history.searchQuery = ""
      await history.applySearchQuery()
      Storage.shared = storage
      do {
        try await history.load()
        try await body()
      } catch {
        try await restore(previous, pinOrder: pinOrder)
        throw error
      }
      try await restore(previous, pinOrder: pinOrder)
    }

    private func restore(_ storage: Storage, pinOrder: PinOrder) async throws {
      await ImageProcessor.shared.waitUntilIdle()
      history.searchQuery = ""
      await history.applySearchQuery()
      history.clearAll()
      history.popupDidClose()
      ThumbnailCache.shared.removeAll()
      _ = await MemoryProbe.settled()
      Storage.shared = storage
      Defaults[.pinOrder] = pinOrder
      try await history.load()
    }

    // Like `Clipboard.checkForChangesInPasteboard` followed by its hook.
    @discardableResult
    private func capture(_ contents: [HistoryItemContent], title: String? = nil) -> HistoryItemDecorator {
      // Every copy has its own change count. It is restored right away, so that the clipboard
      // monitor of the test host doesn't take it for a change of the system clipboard.
      let changeCount = Clipboard.shared.changeCount
      Self.simulatedChangeCount += 1
      Clipboard.shared.changeCount = Self.simulatedChangeCount
      defer { Clipboard.shared.changeCount = changeCount }
      let item = HistoryItem(contents: contents)
      item.application = "com.apple.finder"
      item.title = title ?? item.generateTitle()
      return history.add(item)
    }

    private func captureText(_ index: Int) {
      let text = "Captured text \(index) " + String(repeating: "lorem ipsum dolor sit amet ", count: 80)
      capture([HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(text.utf8))])
    }

    // Titles are set directly, so that searches can tell the images apart.
    private func captureImage(_ png: Data, title: String) -> HistoryItemDecorator {
      capture([HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: png)], title: title)
    }

    // What a list row does when it appears.
    private func showRow(_ decorator: HistoryItemDecorator) async {
      _ = decorator.subtitle
      _ = decorator.accessibilityLabel
      _ = decorator.applicationImage
      guard decorator.hasImage else { return }

      await ImageProcessor.shared.waitUntilIdle()
      guard let fileName = decorator.item.thumbnailFileName, !fileName.isEmpty else {
        Issue.record("Missing thumbnail for \(decorator.title)")
        return
      }
      #expect(await ThumbnailCache.shared.load(
        fileName, fitting: HistoryItemDecorator.thumbnailImageSize, scale: HistoryItemDecorator.displayScale
      ))
      if let thumbnail = decorator.thumbnailImage {
        MemoryProbe.render(thumbnail)
      }
    }

    // What the preview panel does for an item.
    private func showPreview(_ decorator: HistoryItemDecorator) async {
      if decorator.hasImage {
        if let image = await decorator.asyncGetPreviewImage() {
          MemoryProbe.render(image, scale: 1)
        }
        _ = MemoryRegressionTests.previewDimensions(decorator)
        _ = decorator.imageSize
      } else {
        _ = decorator.previewText
      }
    }

    // Dimensions shown in the preview metadata.
    static func previewDimensions(_ decorator: HistoryItemDecorator) -> NSSize? {
      decorator.imageMetadata?.pixelSize
    }

    // What closing the popup does.
    private func closePopup() {
      history.popupDidClose()
    }

    @Test("Text capture memory")
    func textCaptureMemory() async throws {
      try await withTemporaryStore {
        let scenario = "text capture"
        for index in 0..<200 {
          captureText(index)
        }
        let start = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "start", start)

        // SQLite and payload caches fill up during the first copies, so the growth
        // afterwards shows whether every copy keeps memory.
        var warmedUp = start
        for index in 200..<3_200 {
          captureText(index)
          if index % 1_000 == 199 {
            let sample = await MemoryProbe.settled()
            MemoryProbe.report(scenario, "after \(index + 1) captures", sample)
            if index == 1_199 {
              warmedUp = sample
            }
          }
        }
        let end = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "end", end)
        let growth = end - start
        MemoryProbe.report(scenario, "growth after 3000 captures", growth)

        #expect(Storage.shared.statistics().itemCount == 3_200)
        #expect(history.unpinnedItems.count <= history.idleItemLimit)
        let steadyGrowth = end - warmedUp
        MemoryProbe.report(scenario, "growth over the last 2000 captures", steadyGrowth)
        #expect(MemoryProbe.megabytes(growth.footprint) < 70)
        #expect(MemoryProbe.megabytes(steadyGrowth.footprint) < 15)
      }
    }

    @Test("High-resolution screenshot memory")
    func screenshotMemory() async throws {
      try await withTemporaryStore {
        let scenario = "screenshots"
        let screenshots = (0..<8).map { MemoryProbe.screenshotPNG(variant: $0) }
        print("MEM|\(scenario)|PNG size each|\(String(format: "%.1f", MemoryProbe.megabytes(Int64(screenshots[0].count))))")
        let start = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "start", start)

        var peak = start
        for (index, png) in screenshots.enumerated() {
          let decorator = captureImage(png, title: "Screenshot \(index)")
          // The popup shows the new row and the preview of the selected item.
          await showRow(decorator)
          await showPreview(decorator)
          let sample = MemoryProbe.sample()
          peak.footprint = max(peak.footprint, sample.footprint)
          peak.resident = max(peak.resident, sample.resident)
          closePopup()
        }
        MemoryProbe.report(scenario, "peak while processing", peak - start)

        let end = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "end", end)
        let growth = end - start
        MemoryProbe.report(scenario, "retained after 8 screenshots", growth)

        let decorator = try #require(history.unpinnedItems.first)
        #expect(MemoryRegressionTests.previewDimensions(decorator) == NSSize(width: 5_030, height: 3_080))
        // Pasting copies the captured bytes unchanged.
        #expect(decorator.item.imageData == screenshots.last)
        // Each decoded screenshot alone takes 59 MB.
        #expect(MemoryProbe.megabytes(growth.footprint) < 60)
      }
    }

    @Test("Repeated search memory")
    func repeatedSearchMemory() async throws {
      try await withTemporaryStore {
        let scenario = "search"
        try HistoryPerformance.seed(3_000, into: Storage.shared)
        let images = (0..<6).map { MemoryProbe.screenshotPNG(width: 2_400, height: 1_600, variant: $0) }
        for (index, png) in images.enumerated() {
          _ = captureImage(png, title: "needle screenshot \(index)")
        }
        try await history.load()
        await ImageProcessor.shared.waitUntilIdle()

        let queries = ["needle", "lorem", "entry 1", "ipsum dolor", "screenshot", "zzzz"]
        @MainActor func searchRound() async {
          for query in queries {
            history.searchQuery = query
            await history.applySearchQuery()
            for decorator in history.unpinnedItems.prefix(30) {
              await showRow(decorator)
            }
            if let first = history.unpinnedItems.first {
              await showPreview(first)
            }
          }
          history.searchQuery = ""
          await history.applySearchQuery()
          closePopup()
        }

        for _ in 0..<3 {
          await searchRound()
        }
        let start = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "after 3 rounds", start)
        for _ in 0..<12 {
          await searchRound()
        }
        let end = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "after 15 rounds", end)
        let growth = end - start
        MemoryProbe.report(scenario, "growth over 12 rounds", growth)

        #expect(MemoryProbe.megabytes(growth.footprint) < 20)
      }
    }

    @Test("Preview memory")
    func previewMemory() async throws {
      try await withTemporaryStore {
        let scenario = "preview"
        let screenshots = (0..<8).map { MemoryProbe.screenshotPNG(variant: 100 + $0) }
        for (index, png) in screenshots.enumerated() {
          _ = captureImage(png, title: "Preview \(index)")
        }
        for index in 0..<40 {
          captureText(index)
        }
        try await history.load()
        await ImageProcessor.shared.waitUntilIdle()
        let start = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "start", start)

        // Moving the selection through the list and back, as with the arrow keys.
        var peak = start
        let rows = Array(history.unpinnedItems)
        for decorator in rows + rows.reversed() {
          await showRow(decorator)
          await showPreview(decorator)
          let sample = MemoryProbe.sample()
          peak.footprint = max(peak.footprint, sample.footprint)
          peak.resident = max(peak.resident, sample.resident)
        }
        MemoryProbe.report(scenario, "peak while previewing", peak - start)
        let open = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "retained while open", open - start)

        closePopup()
        let end = await MemoryProbe.settled()
        MemoryProbe.report(scenario, "retained after closing", end - start)

        #expect(MemoryProbe.megabytes((open - start).footprint) < 60)
        #expect(MemoryProbe.megabytes((end - start).footprint) < 30)
      }
    }
  }
}
