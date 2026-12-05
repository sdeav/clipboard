import AppKit
import Defaults
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Clipboard

// Screenshots as macOS takes them: PNG at 144 dpi, marked "Screenshot" in their Exif comment.
// Large ones are cached across runs as they take a while to encode.
enum ScreenshotImages {
  // `noiseRows` rows of noise make the PNG as large as real screenshots, which have photos and
  // anti-aliased text on them.
  static func png(
    width: Int, height: Int, seed: UInt64 = 1, isScreenshot: Bool = true, noiseRows: Int = 0, takenAt: String? = nil
  ) -> Data {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Windows and lines of text, like on a desktop.
    var state = seed &* 6_364_136_223_846_793_005 &+ 1
    func next() -> UInt64 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return state >> 33
    }
    // A block of noise, so that the PNG is larger than the payloads stored inline.
    let pixels = context.data!.assumingMemoryBound(to: UInt32.self)
    for row in 0..<min(height, max(noiseRows, 160)) {
      for column in 0..<(noiseRows > 0 ? width : min(width, 160)) {
        pixels[row * context.bytesPerRow / 4 + column] = UInt32(truncatingIfNeeded: next()) | 0xFF00_0000
      }
    }
    for _ in 0..<(width * height / 40_000) {
      let shade = CGFloat(next() % 255) / 255
      context.setFillColor(CGColor(red: shade, green: CGFloat(next() % 255) / 255, blue: 0.5, alpha: 1))
      context.fill(CGRect(
        x: Int(next() % UInt64(width)), y: Int(next() % UInt64(height)),
        width: Int(next() % 300) + 20, height: Int(next() % 24) + 8
      ))
    }

    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
    var properties: [CFString: Any] = [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144]
    if isScreenshot {
      var exif: [CFString: Any] = [kCGImagePropertyExifUserComment: "Screenshot"]
      exif[kCGImagePropertyExifDateTimeOriginal] = takenAt
      properties[kCGImagePropertyExifDictionary] = exif
    }
    CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
    CGImageDestinationFinalize(destination)
    return output as Data
  }

  // The size of a screenshot of two Retina displays side by side.
  static func large(seed: UInt64 = 1) throws -> Data {
    let url = FileManager.default.temporaryDirectory.appending(path: "LargeScreenshot-9400x4052-\(seed)-v2.png")
    if let data = try? Data(contentsOf: url) {
      return data
    }

    let data = autoreleasepool { png(width: 9_400, height: 4_052, seed: seed, noiseRows: 280) }
    try data.write(to: url)
    return data
  }
}

// Counts the requests made to a worker, and fails them when told to.
final class RecordingImageWorker: ImageWorking, @unchecked Sendable {
  private let base: any ImageWorking
  private let lock = NSLock()
  private var thumbnails = 0
  private var previews = 0
  // Sources of this byte count fail, like an image crashing the worker every time.
  var failingByteCount: Int?

  init(_ base: any ImageWorking) {
    self.base = base
  }

  var thumbnailRequests: Int { lock.withLock { thumbnails } }
  var previewRequests: Int { lock.withLock { previews } }

  func thumbnail(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult {
    let failingByteCount = lock.withLock {
      thumbnails += 1
      return self.failingByteCount
    }
    if let failingByteCount, source.load()?.count == failingByteCount {
      return .failed
    }
    return await base.thumbnail(of: source, maxPixelSize: maxPixelSize)
  }

  func preview(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult {
    lock.withLock { previews += 1 }
    return await base.preview(of: source, maxPixelSize: maxPixelSize)
  }
}

struct UnreadableImageWorker: ImageWorking {
  func thumbnail(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult { .unreadable }
  func preview(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult { .unreadable }
}

extension SharedStateTests {
  @MainActor
  final class ImageWorkerTests {
    typealias Capture = EndToEndMemoryTests.Capture

    let history = History.shared
    let savedWorker = ImageProcessor.shared.worker
    let saved: (limit: Int, expiration: HistoryExpiration, ignoredApps: [String], allExcept: Bool,
                types: Set<NSPasteboard.PasteboardType>)

    init() {
      saved = (Defaults[.historyLimit], Defaults[.historyExpiration], Defaults[.ignoredApps],
               Defaults[.ignoreAllAppsExceptListed], Defaults[.enabledPasteboardTypes])
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.ignoredApps] = []
      Defaults[.ignoreAllAppsExceptListed] = false
      Defaults[.enabledPasteboardTypes] = Set(StorageType.all.types)
    }

    deinit {
      let saved = saved
      let savedWorker = savedWorker
      SharedStateTests.onMainActor {
        ImageProcessor.shared.worker = savedWorker
        ImageProcessor.shared.resetFailures()
        Defaults[.historyLimit] = saved.limit
        Defaults[.historyExpiration] = saved.expiration
        Defaults[.ignoredApps] = saved.ignoredApps
        Defaults[.ignoreAllAppsExceptListed] = saved.allExcept
        Defaults[.enabledPasteboardTypes] = saved.types
      }
    }

    private func payload(of item: HistoryItem, in storage: Storage) throws -> Data {
      let url = try #require(item.imageContent?.fileURL)
      return try Data(contentsOf: url)
    }

    private func thumbnailMetadata(of item: HistoryItem, in storage: Storage) throws -> ImageDownsampler.Metadata {
      let name = try #require(item.thumbnailFileName)
      let url = try #require(storage.files.url(of: name, in: .thumbnails))
      return try #require(ImageDownsampler.metadata(of: try Data(contentsOf: url)))
    }

    // MARK: - Naming

    @Test("Screenshots are named by when they were taken, other images \"Image\"")
    func imageNames() async throws {
      let screenshot = ScreenshotImages.png(width: 600, height: 400)
      let photo = ScreenshotImages.png(width: 600, height: 400, isScreenshot: false)
      #expect(ImageDownsampler.isScreenshot(screenshot))
      #expect(!ImageDownsampler.isScreenshot(photo))
      #expect(!ImageDownsampler.isScreenshot(Data("not an image".utf8)))

      try await TestStorage.with { _ in
        let capture = Capture()
        capture.copy(png: screenshot)
        let item = try #require(history.latestItem?.item)
        #expect(item.title == HistoryItem.screenshotTitle(takenAt: item.firstCopiedAt))
        #expect(item.title.hasPrefix("Screenshot 20"))
        capture.copy(png: photo)
        #expect(history.latestItem?.item.title == "Image")
        // Images copied as TIFF, e.g. from browsers, too.
        let tiff = try #require(NSImage(data: photo)?.tiffRepresentation)
        autoreleasepool {
          capture.pasteboard.clearContents()
          capture.pasteboard.setData(tiff, forType: .tiff)
          capture.clipboard.checkForChangesInPasteboard()
        }
        #expect(history.latestItem?.item.title == "Image")
      }
    }

    @Test("Screenshot titles look like the files macOS saves them to")
    func screenshotTitleFormat() throws {
      let timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
      var components = DateComponents(year: 2026, month: 12, day: 4, hour: 18, minute: 15, second: 32)
      components.timeZone = timeZone
      let date = try #require(Calendar(identifier: .gregorian).date(from: components))
      #expect(
        HistoryItem.screenshotTitle(takenAt: date, locale: Locale(identifier: "en_US"), timeZone: timeZone)
          == "Screenshot 2026-12-04 at 6.15.32 PM"
      )
      #expect(
        HistoryItem.screenshotTitle(takenAt: date, locale: Locale(identifier: "de_DE"), timeZone: timeZone)
          == "Screenshot 2026-12-04 at 18.15.32"
      )
    }

    @Test("The time a screenshot was taken is read from it when it records it")
    func screenshotTakenAt() throws {
      let png = ScreenshotImages.png(width: 300, height: 200, takenAt: "2026:11:30 09:05:07")
      let takenAt = try #require(ImageDownsampler.screenshotProperties(of: png)?.takenAt)
      let item = TestStorage.image(png)
      item.firstCopiedAt = .now
      #expect(item.imageTitle == HistoryItem.screenshotTitle(takenAt: takenAt))
      let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: takenAt)
      #expect(components == DateComponents(year: 2026, month: 11, day: 30, hour: 9, minute: 5, second: 7))
      #expect(ImageDownsampler.screenshotProperties(of: ScreenshotImages.png(width: 30, height: 20))?.takenAt == nil)
    }

    @Test("Images copied with their file or web address are named after it")
    func originalFileNames() throws {
      let png = ScreenshotImages.png(width: 300, height: 200)
      func item(_ extra: [HistoryItemContent]) -> HistoryItem {
        HistoryItem(contents: [HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: png)] + extra)
      }
      func content(_ type: NSPasteboard.PasteboardType, _ value: String) -> HistoryItemContent {
        HistoryItemContent(type: type.rawValue, value: Data(value.utf8))
      }

      let file = item([HistoryItemContent(
        type: NSPasteboard.PasteboardType.fileURL.rawValue,
        value: URL(filePath: "/Users/me/Desktop/Holiday photo.png").dataRepresentation
      )])
      #expect(file.generateTitle() == "Holiday photo.png")

      #expect(item([content(.URL, "https://example.com/images/cat%20photo.JPG")]).generateTitle() == "cat photo.JPG")
      // Addresses that don't name an image file aren't a name.
      #expect(item([content(.URL, "https://example.com/view?id=12")]).generateTitle().hasPrefix("Screenshot "))
      #expect(item([content(.URL, "https://example.com/")]).generateTitle().hasPrefix("Screenshot "))
      #expect(item([content(NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-name"), "IMG_0042.HEIC")])
        .generateTitle() == "IMG_0042.HEIC")

      // Several files have no single name.
      let files = item(["/tmp/a.png", "/tmp/b.png"].map {
        HistoryItemContent(type: NSPasteboard.PasteboardType.fileURL.rawValue, value: URL(filePath: $0).dataRepresentation)
      })
      #expect(files.generateTitle().hasPrefix("Screenshot "))
      #expect(!files.generateTitle().isEmpty)
    }

    @Test("Generic and missing image titles are replaced by descriptive ones")
    func genericTitlesAreRenamed() async throws {
      try await TestStorage.with { storage in
        ImageProcessor.shared.worker = RecordingImageWorker(UnavailableImageWorker())
        let screenshot = history.add(TestStorage.image(ScreenshotImages.png(width: 300, height: 200, seed: 6))).item
        let photo = history.add(TestStorage.image(ScreenshotImages.png(width: 300, height: 200, seed: 7, isScreenshot: false))).item
        let named = history.add(TestStorage.image(ScreenshotImages.png(width: 300, height: 200, seed: 8))).item
        let text = history.add(TestStorage.text("Image")).item
        await ImageProcessor.shared.waitUntilIdle()
        for (item, title) in [(screenshot, "Screenshot"), (photo, ""), (named, "Whiteboard.png")] {
          try storage.database.run("UPDATE items SET title = ? WHERE id = ?", .text(title), .integer(try #require(item.rowID)))
          item.title = title
        }
        storage.saveIfNeeded()

        #expect(try storage.renameImageItems(onlyGeneric: true) == 2)
        #expect(try storage.renameImageItems(onlyGeneric: true) == 0)
        #expect(screenshot.title == HistoryItem.screenshotTitle(takenAt: screenshot.firstCopiedAt))
        #expect(photo.title == "Image")
        #expect(named.title == "Whiteboard.png")
        #expect(text.title == "Image")
        #expect(storage.count(where: "title = ''") == 0)
      }
    }

    @Test("Image rows show dimensions, source application and copy time")
    func imageSubtitle() async throws {
      try await TestStorage.with { _ in
        let item = TestStorage.image(ScreenshotImages.png(width: 640, height: 480))
        item.title = item.generateTitle()
        let decorator = history.add(item)
        #expect(decorator.subtitle.hasPrefix("640×480 · "))
        #expect(decorator.imageDimensions == "640×480 (@2x)")

        let text = history.add(TestStorage.text("plain"))
        #expect(!text.subtitle.contains("×"))
      }
    }

    @Test("Titles recognized in images before are replaced, the images are left as they are")
    func recognizedTitlesAreReplaced() async throws {
      try await TestStorage.with { storage in
        ImageProcessor.shared.worker = RecordingImageWorker(UnavailableImageWorker())
        let screenshot = ScreenshotImages.png(width: 800, height: 600, seed: 3)
        let photo = ScreenshotImages.png(width: 800, height: 600, seed: 4, isScreenshot: false)
        let screenshotItem = history.add(TestStorage.image(screenshot)).item
        let photoItem = history.add(TestStorage.image(photo)).item
        let pinned = history.add(TestStorage.image(ScreenshotImages.png(width: 300, height: 200, seed: 5))).item
        pinned.pin = "s"
        let text = history.add(TestStorage.text("recognized text stays")).item
        await ImageProcessor.shared.waitUntilIdle()

        // Titles as text recognition left them.
        for (item, title) in [(screenshotItem, "Build finished in 12 seconds"), (photoItem, "STOP"), (pinned, "Total: 42")] {
          try storage.database.run("UPDATE items SET title = ? WHERE id = ?", .text(title), .integer(try #require(item.rowID)))
          item.title = title
        }
        storage.saveIfNeeded()
        let files = TestStorage.payloadFiles(storage).sorted()
        let before = try [screenshotItem, photoItem, pinned].map { try payload(of: $0, in: storage) }
        let attributes = try files.map {
          try FileManager.default.attributesOfItem(atPath: try #require(storage.files.url(of: $0)).path)[.modificationDate] as? Date
        }

        #expect(try storage.renameImageItems() == 3)
        #expect(try storage.renameImageItems() == 0)

        #expect(screenshotItem.title == HistoryItem.screenshotTitle(takenAt: screenshotItem.firstCopiedAt))
        #expect(photoItem.title == "Image")
        #expect(pinned.title == HistoryItem.screenshotTitle(takenAt: pinned.firstCopiedAt))
        #expect(pinned.pin == "s")
        #expect(text.title == "recognized text stays")
        for (item, title) in [(screenshotItem, screenshotItem.title), (photoItem, "Image"), (text, "recognized text stays")] {
          #expect(storage.count(where: "id = ? AND title = ?", [.integer(try #require(item.rowID)), .text(title)]) == 1)
        }
        // Byte for byte the same files, never rewritten.
        #expect(TestStorage.payloadFiles(storage).sorted() == files)
        #expect(try [screenshotItem, photoItem, pinned].map { try payload(of: $0, in: storage) } == before)
        #expect(before[0] == screenshot)
        #expect(before[1] == photo)
        let attributesAfter = try files.map {
          try FileManager.default.attributesOfItem(atPath: try #require(storage.files.url(of: $0)).path)[.modificationDate] as? Date
        }
        #expect(attributesAfter == attributes)
      }
    }

    // MARK: - Failures

    @Test("Images are stored, shown as placeholders and pasted when the worker is unavailable")
    func workerUnavailable() async throws {
      try await TestStorage.with { storage in
        let worker = RecordingImageWorker(UnavailableImageWorker())
        ImageProcessor.shared.worker = worker
        let capture = Capture()
        let png = ScreenshotImages.png(width: 2_400, height: 1_600, seed: 7)

        capture.copy(png: png)
        // Stored as soon as it is captured, before any thumbnail.
        let decorator = try #require(history.latestItem)
        let item = decorator.item
        let id = try #require(item.rowID)
        #expect(storage.count() == 1)
        #expect(try payload(of: item, in: storage) == png)
        #expect(item.title == HistoryItem.screenshotTitle(takenAt: item.firstCopiedAt))

        await ImageProcessor.shared.waitUntilIdle()
        #expect(worker.thumbnailRequests == 1)
        #expect(item.thumbnailFileName == nil)
        #expect(ImageProcessor.shared.hasFailed(item))
        #expect(TestStorage.thumbnailFiles(storage).isEmpty)

        // Not tried again in this session, so that a crashing image doesn't loop.
        ImageProcessor.shared.enqueue(item, urgent: true)
        decorator.ensureThumbnailImage()
        await ImageProcessor.shared.waitUntilIdle()
        #expect(worker.thumbnailRequests == 1)

        // Placeholders instead of the thumbnail and the preview.
        #expect(decorator.thumbnailImage == nil)
        #expect(await decorator.asyncGetPreviewImage() == nil)
        #expect(decorator.imageDimensions == "2400×1600 (@2x)")

        // Pasting puts the original back. The paste is captured as a copy of the item, whose
        // thumbnail isn't tried again either.
        capture.clipboard.copy(item)
        #expect(capture.pasteboard.data(forType: .png) == png)
        try await Task.sleep(for: .milliseconds(200))
        await ImageProcessor.shared.waitUntilIdle()
        let pasted = try #require(history.latestItem?.item)
        #expect(pasted.rowID != id)
        #expect(pasted.numberOfCopies == 2)
        #expect(worker.thumbnailRequests == 1)
        #expect(try payload(of: pasted, in: storage) == png)

        // Tried again next launch.
        ImageProcessor.shared.resetFailures()
        ImageProcessor.shared.worker = savedWorker
        ImageProcessor.shared.enqueue(pasted)
        await ImageProcessor.shared.waitUntilIdle()
        #expect(try thumbnailMetadata(of: pasted, in: storage).pixelSize == NSSize(width: 720, height: 480))
        #expect(try payload(of: pasted, in: storage) == png)
      }
    }

    @Test("Images the worker cannot read are not tried again")
    func unreadableImages() async throws {
      try await TestStorage.with { storage in
        ImageProcessor.shared.worker = UnreadableImageWorker()
        let png = ScreenshotImages.png(width: 300, height: 300, seed: 8)
        let item = history.add(TestStorage.image(png)).item
        await ImageProcessor.shared.waitUntilIdle()
        #expect(item.thumbnailFileName == "")
        let stored = try payload(of: item, in: storage)
        #expect(stored == png)

        let worker = RecordingImageWorker(savedWorker)
        ImageProcessor.shared.worker = worker
        ImageProcessor.shared.enqueue(item, urgent: true)
        await ImageProcessor.shared.waitUntilIdle()
        #expect(worker.thumbnailRequests == 0)
      }
    }

    @Test("An image failing every time doesn't hold up the others")
    func failingImageDoesNotBlockQueue() async throws {
      try await TestStorage.with { storage in
        let worker = RecordingImageWorker(XPCImageWorker())
        ImageProcessor.shared.worker = worker
        let poison = ScreenshotImages.png(width: 1_000, height: 700, seed: 9)
        worker.failingByteCount = poison.count
        let capture = Capture()

        capture.copy(png: poison)
        let failed = try #require(history.latestItem?.item)
        let others = (10..<14).map { seed -> HistoryItem in
          capture.copy(png: ScreenshotImages.png(width: 1_000, height: 700, seed: UInt64(seed)))
          return history.latestItem!.item
        }
        await ImageProcessor.shared.waitUntilIdle()

        #expect(failed.thumbnailFileName == nil)
        #expect(try payload(of: failed, in: storage) == poison)
        for item in others {
          #expect(try thumbnailMetadata(of: item, in: storage).pixelSize.width == 720)
        }
        #expect(storage.count() == 5)
      }
    }

    @Test("A crashed worker is relaunched and the request is retried")
    func workerCrash() async throws {
      let worker = XPCImageWorker()
      let png = TestStorage.png(width: 1_200, height: 800)
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      let crashed = try #require(worker.serviceProcessIdentifier)

      #expect(await worker.injectFault(.crash))
      guard case .made(let thumbnail) = await worker.thumbnail(of: .data(png), maxPixelSize: 720) else {
        Issue.record("The retried request failed")
        return
      }
      #expect(ImageDownsampler.metadata(of: thumbnail)?.pixelSize == NSSize(width: 720, height: 480))
      let relaunched = try #require(worker.serviceProcessIdentifier)
      #expect(relaunched != crashed)

      // Previews too.
      #expect(await worker.injectFault(.crash))
      guard case .made(let preview) = await worker.preview(of: .data(png), maxPixelSize: 600) else {
        Issue.record("The retried preview failed")
        return
      }
      #expect(PreviewBitmap.decode(preview)?.width == 600)
    }

    @Test("A hanging worker times out, and the next request gets a new one")
    func workerHang() async throws {
      let worker = XPCImageWorker(timeout: 2)
      let png = TestStorage.png(width: 1_200, height: 800)
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      let hung = try #require(worker.serviceProcessIdentifier)

      #expect(await worker.injectFault(.hang))
      var clock = ContinuousClock.now
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) == .failed)
      let timedOut = ContinuousClock.now - clock
      print("Worker|hang|request abandoned after|\(timedOut)")
      #expect(timedOut < .seconds(6))

      // launchd relaunches a service that ran for less than 10 seconds after up to 10 seconds,
      // which the default timeout allows for.
      let next = XPCImageWorker()
      clock = .now
      #expect(await next.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      print("Worker|hang|next request served after|\(ContinuousClock.now - clock)")
      #expect(ContinuousClock.now - clock < .seconds(15))
      #expect(next.serviceProcessIdentifier != hung)
    }

    @Test("Requests fail without crashing when the service cannot be launched")
    func workerMissing() async throws {
      let worker = XPCImageWorker(serviceName: "com.sdeav.Clipboard.MissingService", timeout: 5)
      let png = TestStorage.png(width: 200, height: 200)
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) == .failed)
      #expect(await worker.preview(of: .data(png), maxPixelSize: 720) == .failed)
      let url = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString).png")
      #expect(await worker.thumbnail(of: .file(url), maxPixelSize: 720) == .failed)
    }

    @Test("The worker is bundled with the app")
    func workerIsBundled() throws {
      #expect(XPCImageWorker.isAvailable)
      #expect(ImageProcessor.shared.worker is XPCImageWorker)
      let url = Bundle.main.bundleURL.appending(path: "Contents/XPCServices/\(XPCImageWorker.serviceBundleName)")
      let bundle = try #require(Bundle(url: url))
      #expect(bundle.bundleIdentifier == ImageWorkerService.name)
      #expect((bundle.infoDictionary?["XPCService"] as? [String: Any])?["ServiceType"] as? String == "Application")
      let executable = try #require(bundle.executableURL)
      #expect(FileManager.default.isExecutableFile(atPath: executable.path))
    }

    // MARK: - Lifecycle

    @Test("The worker isn't started for text capture, search or pasting")
    func workerNotStartedForText() async throws {
      try await TestStorage.with { storage in
        let service = XPCImageWorker()
        let worker = RecordingImageWorker(service)
        let previewRequests = PreviewImageLoader.shared.workerRequests
        ImageProcessor.shared.worker = worker
        let capture = Capture()
        for index in 0..<20 {
          capture.copy(text: "text copy \(index)")
        }
        history.add(TestStorage.text("needle"))

        history.popupWillOpen()
        history.ensureLoaded(count: 30)
        for row in history.unpinnedItems {
          row.ensureThumbnailImage()
          row.ensurePreviewImage()
          _ = row.previewText
        }
        history.searchQuery = "needle"
        await history.applySearchQuery()
        #expect(history.unpinnedSearchResultCount == 1)
        history.searchQuery = ""
        await history.applySearchQuery()
        let item = try #require(history.unpinnedItems.first?.item)
        capture.clipboard.copy(item)
        #expect(capture.pasteboard.string(forType: .string) == item.text)
        history.popupDidClose()
        await ImageProcessor.shared.waitUntilIdle()

        #expect(worker.thumbnailRequests == 0)
        #expect(PreviewImageLoader.shared.workerRequests == previewRequests)
        #expect(!service.isConnected)
        #expect(storage.count() == 21)
      }
    }

    @Test("Copying an image again doesn't process it again")
    func duplicatesAreNotProcessedAgain() async throws {
      try await TestStorage.with { storage in
        let worker = RecordingImageWorker(XPCImageWorker())
        ImageProcessor.shared.worker = worker
        let capture = Capture()
        let png = ScreenshotImages.png(width: 1_500, height: 1_000, seed: 20)

        capture.copy(png: png)
        let first = try #require(history.latestItem?.item)
        // Rows of the new item ask for the thumbnail meanwhile.
        ImageProcessor.shared.enqueue(first, urgent: true)
        ImageProcessor.shared.enqueue(first, urgent: true)
        await ImageProcessor.shared.waitUntilIdle()
        capture.copy(text: "in between")
        capture.copy(png: png)
        await ImageProcessor.shared.waitUntilIdle()

        #expect(worker.thumbnailRequests == 1)
        #expect(storage.count() == 2)
        #expect(TestStorage.payloadFiles(storage).count == 1)
        #expect(TestStorage.thumbnailFiles(storage).count == 1)
        let item = try #require(history.latestItem?.item)
        #expect(item.numberOfCopies == 2)
        #expect(try payload(of: item, in: storage) == png)
      }
    }

    @Test("The worker exits 10 seconds after its last request and is relaunched on demand")
    func workerExitsWhenIdle() async throws {
      let worker = XPCImageWorker()
      let png = TestStorage.png(width: 400, height: 300)
      #expect(!worker.isConnected)

      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      let first = try #require(worker.serviceProcessIdentifier)
      // Requests keep it running.
      try await Task.sleep(for: .seconds(6))
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      #expect(worker.serviceProcessIdentifier == first)
      try await Task.sleep(for: .seconds(6))
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      #expect(worker.serviceProcessIdentifier == first)

      // Idle for longer than 10 seconds: it exited and a new one serves the next request.
      try await Task.sleep(for: .seconds(12))
      #expect(await worker.thumbnail(of: .data(png), maxPixelSize: 720) != .failed)
      let second = try #require(worker.serviceProcessIdentifier)
      #expect(second != first)
    }

    // MARK: - Large screenshots and memory

    @Test("Large screenshots are stored intact and only reduced in the worker")
    func largeScreenshot() async throws {
      let png = try ScreenshotImages.large()
      try await TestStorage.with { storage in
        ImageProcessor.shared.worker = savedWorker
        let capture = Capture()
        capture.copy(text: "warm up")
        let base = await ProcessMemory.settled()

        let clock = ContinuousClock.now
        capture.copy(png: png)
        let captured = ContinuousClock.now - clock
        let item = try #require(history.latestItem?.item)
        // Stored before its thumbnail is made.
        #expect(item.thumbnailFileName == nil)
        #expect(try payload(of: item, in: storage) == png)
        #expect(item.title == HistoryItem.screenshotTitle(takenAt: item.firstCopiedAt))
        #expect(item.imageMetadata?.pixelSize == NSSize(width: 9_400, height: 4_052))
        #expect(item.imageMetadata?.scale == 2)

        await ImageProcessor.shared.waitUntilIdle()
        let processed = ContinuousClock.now - clock
        let thumbnail = try thumbnailMetadata(of: item, in: storage).pixelSize
        #expect(thumbnail.width == 720 && (310...311).contains(thumbnail.height))

        let decorator = try #require(history.latestItem)
        history.popupWillOpen()
        let preview = try #require(await decorator.asyncGetPreviewImage())
        let previewSize = HistoryItemDecorator.previewImageSize
        #expect(preview.size.width <= previewSize.width && preview.size.height <= previewSize.height)
        history.popupDidClose()

        capture.clipboard.copy(item)
        #expect(capture.pasteboard.data(forType: .png) == png)
        try await Task.sleep(for: .milliseconds(200))
        let pasted = try #require(history.latestItem?.item)
        let after = await ProcessMemory.settled()
        print(String(
          format: "Worker|large screenshot|%.1f MB|captured in %@|thumbnail after %@|live heap %+.1f MB",
          Double(png.count) / 1_048_576, "\(captured)", "\(processed)", after.referenced - base.referenced
        ))
        // The 152 MB bitmap of the screenshot is never decoded in the app.
        #expect(after.referenced - base.referenced < 20)
        #expect(try payload(of: pasted, in: storage) == png)
        #expect(TestStorage.payloadFiles(storage).count == 1)
      }
    }

    @Test("Memory stays bounded across screenshots and worker crashes")
    func memoryAcrossWorkerCrashes() async throws {
      try ScreenshotFixtures.prepare(count: 30)
      try await TestStorage.with { storage in
        let service = XPCImageWorker()
        ImageProcessor.shared.worker = service
        let capture = Capture()
        for index in 0..<10 {
          capture.copy(text: "warm up \(index)")
        }
        let base = await ProcessMemory.settled()
        var samples: [Int: ProcessMemory.Sample] = [:]
        var pids: Set<pid_t> = []
        for index in 0..<30 {
          if index % 5 == 4 {
            #expect(await service.injectFault(.crash))
          }
          try autoreleasepool {
            capture.copy(png: try ScreenshotFixtures.data(index))
          }
          await ImageProcessor.shared.waitUntilIdle()
          service.serviceProcessIdentifier.map { _ = pids.insert($0) }
          if [10, 30].contains(index + 1) {
            history.popupDidClose()
            samples[index + 1] = await ProcessMemory.settled()
          }
        }

        #expect(storage.count() == 40)
        #expect(TestStorage.payloadFiles(storage).count == 30)
        #expect(TestStorage.thumbnailFiles(storage).count == 30)
        #expect(ImageProcessor.shared.failed.isEmpty)
        #expect(pids.count >= 6)
        let growth = samples[30]!.referenced - samples[10]!.referenced
        print(String(
          format: "Worker|crashes|%d worker processes for 30 screenshots|live heap %+.1f MB, growth 10→30 %+.1f MB",
          pids.count, samples[30]!.referenced - base.referenced, growth
        ))
        #expect(growth < 8)
        #expect(samples[30]!.referenced - base.referenced < 20)
      }
    }
  }
}

// MARK: - Previews

extension SharedStateTests.ImageWorkerTests {
  private func pixelWidth(_ image: NSImage?) -> Int? {
    image?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width
  }

  private func previewFiles(_ storage: Storage) -> [String] {
    storage.files.fileNames(in: .previews).filter { !$0.hasPrefix(".") }
  }

  private func copyImages(_ count: Int, width: Int = 2_400, height: Int = 1_600) async -> [HistoryItemDecorator] {
    let capture = Capture()
    for index in 0..<count {
      capture.copy(png: ScreenshotImages.png(width: width, height: height, seed: UInt64(20 + index)))
    }
    await ImageProcessor.shared.waitUntilIdle()
    return Array(History.shared.unpinnedItems.filter(\.hasImage).prefix(count))
  }

  @Test("Previews are made once by the worker, then read from disk")
  func previewsAreCached() async throws {
    try await TestStorage.with { storage in
      let worker = RecordingImageWorker(XPCImageWorker())
      ImageProcessor.shared.worker = worker
      let loader = PreviewImageLoader.shared
      let decorator = try #require(await copyImages(1).first)
      let metadata = try #require(decorator.imageMetadata)
      let thumbnails = worker.thumbnailRequests
      let requests = loader.workerRequests
      let bounds = NSSize(width: 1_000, height: 1_000)

      let image = try #require(await decorator.asyncGetPreviewImage(fitting: bounds))
      #expect(loader.workerRequests == requests + 1)
      #expect(worker.previewRequests == 1)
      #expect(worker.thumbnailRequests == thumbnails)
      let pixels = PreviewImageLoader.previewPixels(
        PreviewImageLoader.pixels(for: metadata, fitting: bounds, scale: HistoryItemDecorator.displayScale),
        metadata: metadata
      )
      #expect(pixels > ImageProcessor.thumbnailMaxPixelSize)
      #expect(pixelWidth(image) == pixels)
      #expect(image.size == ImageDownsampler.fittedSize(metadata.pointSize, in: bounds))
      let thumbnail = try #require(decorator.item.thumbnailFileName)
      #expect(previewFiles(storage) == [PayloadStore.previewName(of: thumbnail, pixels: pixels)])

      // Shown again: from memory, then from disk once released, never by the worker.
      #expect(await decorator.asyncGetPreviewImage(fitting: bounds) === image)
      HistoryItemDecorator.releasePreviewImages()
      #expect(decorator.previewImage == nil)
      let reloaded = try #require(await decorator.asyncGetPreviewImage(fitting: bounds))
      #expect(pixelWidth(reloaded) == pixels)
      // A smaller panel keeps the preview decoded.
      #expect(await decorator.asyncGetPreviewImage(fitting: NSSize(width: 500, height: 500)) === reloaded)
      #expect(loader.workerRequests == requests + 1)
      #expect(worker.previewRequests == 1)
      #expect(worker.thumbnailRequests == thumbnails)
      HistoryItemDecorator.releasePreviewImages()
    }
  }

  @Test("Previews the thumbnail is large enough for are made from it, without the worker")
  func thumbnailSizedPreviews() async throws {
    try await TestStorage.with { storage in
      let worker = RecordingImageWorker(XPCImageWorker())
      ImageProcessor.shared.worker = worker
      let loader = PreviewImageLoader.shared
      let large = try #require(await copyImages(1).first)
      let small = try #require(await copyImages(1, width: 500, height: 300).first)
      let thumbnails = worker.thumbnailRequests
      let requests = loader.workerRequests

      // 300 points are at most 600 pixels, which the 720 pixels of the thumbnail cover.
      let preview = try #require(await large.asyncGetPreviewImage(fitting: NSSize(width: 300, height: 300)))
      #expect(preview.size == ImageDownsampler.fittedSize(try #require(large.imageMetadata).pointSize, in: NSSize(width: 300, height: 300)))
      // The thumbnail of an image smaller than thumbnails is the whole image.
      let whole = try #require(await small.asyncGetPreviewImage(fitting: NSSize(width: 1_500, height: 1_500)))
      #expect(pixelWidth(whole) == 500)
      #expect(loader.workerRequests == requests)
      #expect(worker.thumbnailRequests == thumbnails)
      #expect(worker.previewRequests == 0)
      #expect(previewFiles(storage).isEmpty)
      HistoryItemDecorator.releasePreviewImages()
    }
  }

  @Test("Skipping through previews has the worker make only the one shown, and keeps only it decoded")
  func rapidNavigation() async throws {
    try await TestStorage.with { storage in
      ImageProcessor.shared.worker = XPCImageWorker()
      let loader = PreviewImageLoader.shared
      let rows = await copyImages(5)
      #expect(rows.count == 5)
      let requests = loader.workerRequests
      let bounds = NSSize(width: 1_000, height: 1_000)

      // Selected faster than the debounce, like a held arrow key.
      var skipped: [Task<NSImage?, Never>] = []
      for row in rows.dropLast() {
        skipped.append(Task { await row.asyncGetPreviewImage(fitting: bounds) })
        try await Task.sleep(for: .milliseconds(20))
      }
      let last = try #require(rows.last)
      let image = await last.asyncGetPreviewImage(fitting: bounds)
      #expect(image != nil)
      for task in skipped {
        #expect(await task.value == nil)
      }
      #expect(loader.workerRequests == requests + 1)
      #expect(previewFiles(storage).count == 1)
      #expect(rows.dropLast().allSatisfy { $0.previewImage == nil })
      #expect(last.previewImage === image)

      // Another one shown releases the previous one before it is decoded.
      #expect(await rows[0].asyncGetPreviewImage(fitting: bounds) != nil)
      #expect(last.previewImage == nil)
      #expect(rows[0].previewImage != nil)
      HistoryItemDecorator.releasePreviewImages()
      #expect(rows[0].previewImage == nil)
    }
  }

  @Test("Previews are deleted with their image, and bounded on disk")
  func previewFilesAreCleanedUp() async throws {
    try await TestStorage.with { storage in
      ImageProcessor.shared.worker = XPCImageWorker()
      let rows = await copyImages(2)
      let bounds = NSSize(width: 1_000, height: 1_000)
      for row in rows {
        #expect(await row.asyncGetPreviewImage(fitting: bounds) != nil)
      }
      #expect(previewFiles(storage).count == 2)
      let kept = try #require(rows[1].item.thumbnailFileName)

      History.shared.delete(rows[0])
      #expect(previewFiles(storage).count == 1)
      #expect(previewFiles(storage).allSatisfy { PayloadStore.previewOwner($0) == (kept as NSString).deletingPathExtension })

      // Previews of thumbnails that are gone, e.g. after a crash, are removed with orphans.
      try Data(count: 1_000).write(to: try #require(storage.files.url(of: "gone-1024.preview", in: .previews)))
      #expect(storage.removeOrphanedFiles(minimumAge: 0) == 1)
      #expect(previewFiles(storage).count == 1)

      // The least recently shown previews are removed beyond the limit.
      for (index, name) in ["a-256.preview", "b-256.preview", "c-256.preview"].enumerated() {
        let url = try #require(storage.files.url(of: name, in: .previews))
        try Data(count: 1_000).write(to: url)
        try FileManager.default.setAttributes(
          [.modificationDate: Date.now.addingTimeInterval(Double(index - 100))], ofItemAtPath: url.path
        )
      }
      storage.files.touchPreview("a-256.preview")
      let total = storage.files.size(of: .previews)
      #expect(storage.files.trimPreviews(toByteLimit: total - 1_500) == 2)
      #expect(Set(previewFiles(storage)).isSuperset(of: ["a-256.preview"]))
      #expect(!previewFiles(storage).contains("b-256.preview"))

      try storage.deleteAll(includingPinned: true)
      #expect(previewFiles(storage).filter { !["a-256.preview", "c-256.preview"].contains($0) }.isEmpty)
      HistoryItemDecorator.releasePreviewImages()
    }
  }
}

// MARK: - Rows and preview loading

// Delays thumbnails, like a large screenshot the worker takes a while to reduce.
struct DelayedImageWorker: ImageWorking {
  let base: any ImageWorking
  let delay: Duration

  func thumbnail(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult {
    try? await Task.sleep(for: delay)
    return await base.thumbnail(of: source, maxPixelSize: maxPixelSize)
  }

  func preview(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult {
    await base.preview(of: source, maxPixelSize: maxPixelSize)
  }
}

// Records that an observed value changed.
final class ObservationFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false

  var didFire: Bool { lock.withLock { fired } }

  func fire() {
    lock.withLock { fired = true }
  }
}

extension SharedStateTests.ImageWorkerTests {
  private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  @Test("A row requesting its thumbnail before it is made is updated once it is, and keeps its title")
  func rowThumbnailCompletes() async throws {
    try await TestStorage.with { _ in
      ImageProcessor.shared.worker = DelayedImageWorker(base: XPCImageWorker(), delay: .milliseconds(300))
      ThumbnailCache.shared.removeAll()
      let capture = Capture()
      capture.copy(png: ScreenshotImages.png(width: 2_400, height: 1_600, seed: 43))
      let row = try #require(history.latestItem)
      let title = row.title
      #expect(title.hasPrefix("Screenshot 20"))
      #expect(row.item.thumbnailFileName == nil)
      #expect(row.thumbnailImage == nil)

      // Like the row's view, which SwiftUI updates when what it read changes.
      let updated = ObservationFlag()
      _ = withObservationTracking { row.thumbnailImage } onChange: { updated.fire() }
      // Requested again meanwhile, e.g. by the popup opening, without waiting twice.
      row.ensureThumbnailImage()
      row.ensureThumbnailImage()
      await ImageProcessor.shared.waitUntilIdle()
      await waitUntil { row.thumbnailImage != nil }

      #expect(updated.didFire)
      #expect(row.thumbnailImage != nil)
      #expect(row.item.thumbnailFileName?.isEmpty == false)
      #expect(row.title == title)
      #expect(row.item.title == title)
      #expect(row.subtitle.hasPrefix("2400×1600"))
      // Decoded again after being dropped from the cache, still with its title.
      ThumbnailCache.shared.removeAll()
      #expect(row.thumbnailImage == nil)
      row.ensureThumbnailImage()
      await waitUntil { row.thumbnailImage != nil }
      #expect(row.thumbnailImage != nil)
      #expect(row.title == title)
    }
  }

  @Test("Opening and closing the popup is observable, for rows and previews to load then")
  func popupOpenStateIsObservable() async throws {
    try await TestStorage.with { _ in
      history.popupDidClose()
      #expect(!history.isPopupOpen)
      let opened = ObservationFlag()
      _ = withObservationTracking { history.isPopupOpen } onChange: { opened.fire() }
      history.popupWillOpen()
      #expect(opened.didFire)
      #expect(history.isPopupOpen)

      let loader = PreviewImageLoader.shared
      let revision = loader.revision
      let closed = ObservationFlag()
      let released = ObservationFlag()
      _ = withObservationTracking { history.isPopupOpen } onChange: { closed.fire() }
      _ = withObservationTracking { loader.revision } onChange: { released.fire() }
      history.popupDidClose()
      #expect(closed.didFire)
      #expect(released.didFire)
      #expect(!history.isPopupOpen)
      #expect(loader.revision > revision)
    }
  }

  @Test("A preview request cancelled by releasing it returns, and the preview loads when requested again")
  func cancelledPreviewLoadsAgain() async throws {
    try await TestStorage.with { _ in
      ImageProcessor.shared.worker = XPCImageWorker()
      let loader = PreviewImageLoader.shared
      let row = try #require(await copyImages(1, width: 2_600, height: 1_700).first)
      let bounds = NSSize(width: 1_000, height: 1_000)
      let revision = loader.revision

      // Waiting for the debounce before the worker makes it.
      let cancelled = Task { await row.asyncGetPreviewImage(fitting: bounds) }
      try await Task.sleep(for: .milliseconds(20))
      row.cleanupImages()
      #expect(await cancelled.value == nil)
      #expect(row.previewImage == nil)
      #expect(loader.revision > revision)

      let image = try #require(await row.asyncGetPreviewImage(fitting: bounds))
      #expect(row.previewImage === image)

      // Requests of another item replace it; the one replaced ends rather than wait.
      let other = try #require(await copyImages(1, width: 2_500, height: 1_700).first)
      HistoryItemDecorator.releasePreviewImages()
      let replaced = Task { await row.asyncGetPreviewImage(fitting: bounds) }
      try await Task.sleep(for: .milliseconds(5))
      let shown = await other.asyncGetPreviewImage(fitting: bounds)
      _ = await replaced.value
      #expect(shown != nil)
      #expect(other.previewImage === shown)
      HistoryItemDecorator.releasePreviewImages()
    }
  }

  @Test("Previews stored before are read without the debounce, the worker or decoding the original")
  func cachedPreviewsSkipDebounceAndWorker() async throws {
    try await TestStorage.with { _ in
      ImageProcessor.shared.worker = XPCImageWorker()
      let loader = PreviewImageLoader.shared
      let rows = await copyImages(3)
      let bounds = NSSize(width: 1_000, height: 1_000)
      for row in rows {
        #expect(await row.asyncGetPreviewImage(fitting: bounds) != nil)
      }
      HistoryItemDecorator.releasePreviewImages()

      let savedDebounce = PreviewImageLoader.debounce
      defer { PreviewImageLoader.debounce = savedDebounce }
      PreviewImageLoader.debounce = .seconds(30)
      // A worker not yet launched, which browsing must not launch.
      let service = XPCImageWorker()
      let worker = RecordingImageWorker(service)
      ImageProcessor.shared.worker = worker
      let requests = loader.workerRequests
      let clock = ContinuousClock()
      let elapsed = try await clock.measure {
        for row in rows + rows.reversed() {
          let image = try #require(await row.asyncGetPreviewImage(fitting: bounds))
          #expect(row.previewImage === image)
        }
      }

      #expect(elapsed < .seconds(5))
      #expect(loader.workerRequests == requests)
      #expect(worker.previewRequests == 0)
      #expect(worker.thumbnailRequests == 0)
      #expect(!service.isConnected)
      HistoryItemDecorator.releasePreviewImages()
    }
  }

  @Test("An image stored without a thumbnail gets one before its preview, so that the preview is stored")
  func previewOfImageWithoutThumbnail() async throws {
    try await TestStorage.with { storage in
      // Stored while the worker failed, e.g. crashed.
      ImageProcessor.shared.worker = UnavailableImageWorker()
      let capture = Capture()
      capture.copy(png: ScreenshotImages.png(width: 2_400, height: 1_600, seed: 44))
      await ImageProcessor.shared.waitUntilIdle()
      let row = try #require(history.latestItem)
      #expect(row.item.thumbnailFileName == nil)
      // Tried again, like after relaunching.
      ImageProcessor.shared.resetFailures()
      let worker = RecordingImageWorker(XPCImageWorker())
      ImageProcessor.shared.worker = worker
      let loader = PreviewImageLoader.shared
      let requests = loader.workerRequests
      let bounds = NSSize(width: 1_000, height: 1_000)

      #expect(await row.asyncGetPreviewImage(fitting: bounds) != nil)
      let thumbnail = try #require(row.item.thumbnailFileName)
      #expect(!thumbnail.isEmpty)
      #expect(worker.thumbnailRequests == 1)
      #expect(previewFiles(storage).count == 1)
      #expect(previewFiles(storage).allSatisfy { PayloadStore.previewOwner($0) == (thumbnail as NSString).deletingPathExtension })

      HistoryItemDecorator.releasePreviewImages()
      #expect(await row.asyncGetPreviewImage(fitting: bounds) != nil)
      #expect(loader.workerRequests == requests + 1)
      #expect(worker.previewRequests == 1)
      #expect(worker.thumbnailRequests == 1)
      HistoryItemDecorator.releasePreviewImages()
    }
  }
}
