import AppKit
import Defaults
import Testing
@testable import Clipboard

// Runs tests on a storage of their own in a new directory, used by `History.shared`, and
// restores the shared one afterwards.
@MainActor
enum TestStorage {
  static func makeDirectory(_ name: String = "Storage") throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  static func with(
    directory: URL? = nil,
    _ body: (Storage) async throws -> Void
  ) async throws {
    let saved = Storage.shared
    let history = History.shared
    history.searchQuery = ""
    await history.applySearchQuery()
    await ImageProcessor.shared.waitUntilIdle()

    let directory = try directory ?? makeDirectory()
    let storage = Storage(directory: directory, migratingLegacyStore: false)
    Storage.shared = storage
    ThumbnailCache.shared.removeAll()
    try await history.load()

    var failure: Error?
    do {
      try await body(storage)
    } catch {
      failure = error
    }

    history.searchQuery = ""
    await history.applySearchQuery()
    await ImageProcessor.shared.waitUntilIdle()
    HistoryItemDecorator.releasePreviewImages()
    Storage.shared = saved
    ThumbnailCache.shared.removeAll()
    try? await history.load()
    try? FileManager.default.removeItem(at: directory)
    if let failure {
      throw failure
    }
  }

  // Titled like copies captured by `Clipboard`.
  static func text(_ string: String) -> HistoryItem {
    let item = HistoryItem(contents: [HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(string.utf8))])
    item.title = item.generateTitle()
    return item
  }

  static func image(_ data: Data, type: NSPasteboard.PasteboardType = .png) -> HistoryItem {
    HistoryItem(contents: [HistoryItemContent(type: type.rawValue, value: data)])
  }

  // A PNG with noise, so that it doesn't compress below the file threshold.
  static func png(width: Int = 400, height: Int = 300, seed: UInt64 = 1) -> Data {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    var state = seed &* 6_364_136_223_846_793_005 &+ 1
    let pixels = context.data!.assumingMemoryBound(to: UInt32.self)
    for index in 0..<(context.bytesPerRow / 4 * height) {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      pixels[index] = UInt32(truncatingIfNeeded: state >> 32) | 0xFF00_0000
    }
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
  }

  static func payloadFiles(_ storage: Storage) -> [String] {
    storage.files.fileNames(in: .payloads).filter { !$0.hasPrefix(".") }
  }

  static func thumbnailFiles(_ storage: Storage) -> [String] {
    storage.files.fileNames(in: .thumbnails).filter { !$0.hasPrefix(".") }
  }
}

extension SharedStateTests {
  @MainActor
  final class StorageIntegrityTests {
    let history = History.shared
    let savedLimit = Defaults[.historyLimit]
    let savedExpiration = Defaults[.historyExpiration]

    init() {
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
    }

    deinit {
      SharedStateTests.onMainActor {
        Defaults[.historyLimit] = savedLimit
        Defaults[.historyExpiration] = savedExpiration
      }
    }

    @Test("Images are stored in files byte for byte, outside the database")
    func imagesAreStoredInFilesLosslessly() async throws {
      try await TestStorage.with { storage in
        let png = TestStorage.png()
        let decorator = history.add(TestStorage.image(png))
        let id = try #require(decorator.item.rowID)

        #expect(TestStorage.payloadFiles(storage).count == 1)
        let inline = try storage.database.query(
          "SELECT value IS NULL, file IS NOT NULL, byte_count FROM contents WHERE item_id = ?", .integer(id)
        ) { ($0.bool(0), $0.bool(1), $0.int(2)) }
        #expect(inline.count == 1)
        #expect(inline.first?.0 == true)
        #expect(inline.first?.1 == true)
        #expect(inline.first?.2 == png.count)

        let reopened = Storage(directory: storage.directory, migratingLegacyStore: false)
        let reloaded = try #require(reopened.items(where: "1").first)
        #expect(reloaded.imageData == png)
        #expect(reloaded.imageMetadata?.pixelSize == NSSize(width: 400, height: 300))
        #expect(reloaded.imageByteCount == png.count)
      }
    }

    @Test("New copies don't keep their contents loaded")
    func newCopiesReleaseContents() async throws {
      try await TestStorage.with { _ in
        weak var content: HistoryItemContent?
        var decorator: HistoryItemDecorator?
        autoreleasepool {
          let item = TestStorage.image(TestStorage.png())
          content = item.contents.first
          decorator = history.add(item)
        }

        #expect(content == nil)
        #expect(decorator?.item.contents.count == 1)
      }
    }

    @Test("Small texts stay in the database, large ones go to files")
    func textsAreInlineUntilLarge() async throws {
      try await TestStorage.with { storage in
        history.add(TestStorage.text("short text"))
        #expect(TestStorage.payloadFiles(storage).isEmpty)

        let large = String(repeating: "0123456789abcdef", count: PayloadStore.textFileThreshold / 16 + 1)
        let decorator = history.add(TestStorage.text(large))
        #expect(TestStorage.payloadFiles(storage).count == 1)
        #expect(decorator.item.text == large)
      }
    }

    @Test("Thumbnails are made once, as separate small files")
    func thumbnailsAreSeparateFiles() async throws {
      try await TestStorage.with { storage in
        let decorator = history.add(TestStorage.image(TestStorage.png(width: 2_400, height: 1_600)))
        await ImageProcessor.shared.waitUntilIdle()

        let thumbnail = try #require(decorator.item.thumbnailFileName)
        #expect(!thumbnail.isEmpty)
        #expect(TestStorage.thumbnailFiles(storage) == [thumbnail])
        let data = try #require(storage.files.read(thumbnail, in: .thumbnails))
        let metadata = try #require(ImageDownsampler.metadata(of: data))
        #expect(max(metadata.pixelSize.width, metadata.pixelSize.height) == CGFloat(ImageProcessor.thumbnailMaxPixelSize))
        // The original is unchanged.
        #expect(decorator.item.imageMetadata?.pixelSize == NSSize(width: 2_400, height: 1_600))

        #expect(await ThumbnailCache.shared.load(thumbnail, fitting: HistoryItemDecorator.thumbnailImageSize, scale: 2))
        #expect(decorator.thumbnailImage != nil)
      }
    }

    @Test("Deleting items removes their payload and thumbnail files")
    func deletionRemovesFiles() async throws {
      try await TestStorage.with { storage in
        let first = history.add(TestStorage.image(TestStorage.png(seed: 1)))
        let second = history.add(TestStorage.image(TestStorage.png(seed: 2)))
        await ImageProcessor.shared.waitUntilIdle()
        #expect(TestStorage.payloadFiles(storage).count == 2)
        #expect(TestStorage.thumbnailFiles(storage).count == 2)

        history.delete(first)
        #expect(TestStorage.payloadFiles(storage).count == 1)
        #expect(TestStorage.thumbnailFiles(storage).count == 1)
        #expect(first.item.rowID == nil)

        history.clear()
        #expect(TestStorage.payloadFiles(storage).isEmpty)
        #expect(TestStorage.thumbnailFiles(storage).isEmpty)
        #expect(second.item.rowID == nil)
        let scalar = try storage.database.scalar("SELECT count(*) FROM file_deletions")
        #expect(scalar == 0)
      }
    }

    @Test("Clearing the history keeps pinned items and their files")
    func clearingKeepsPins() async throws {
      try await TestStorage.with { storage in
        let pinned = history.add(TestStorage.image(TestStorage.png(seed: 1)))
        history.togglePin(pinned)
        history.add(TestStorage.image(TestStorage.png(seed: 2)))
        Storage.shared.saveIfNeeded()

        history.clear()
        #expect(storage.count() == 1)
        #expect(TestStorage.payloadFiles(storage).count == 1)
        #expect(Storage.shared.pinnedItems().first?.imageData != nil)
      }
    }

    @Test("Retention removes the files of removed items")
    func retentionRemovesFiles() async throws {
      try await TestStorage.with { storage in
        Defaults[.historyLimit] = 2
        for seed in 1...4 {
          history.add(TestStorage.image(TestStorage.png(seed: UInt64(seed))))
        }
        #expect(storage.count() == 2)
        #expect(TestStorage.payloadFiles(storage).count == 2)
      }
    }

    @Test("Copying an image again reuses its stored file")
    func duplicatesReuseFiles() async throws {
      try await TestStorage.with { storage in
        let png = TestStorage.png()
        history.add(TestStorage.image(png))
        let files = TestStorage.payloadFiles(storage)
        let second = history.add(TestStorage.image(png))

        #expect(storage.count() == 1)
        #expect(second.item.numberOfCopies == 2)
        #expect(TestStorage.payloadFiles(storage) == files)
        #expect(second.item.imageData == png)
      }
    }

    @Test("Duplicates are found among all stored items, not only loaded ones")
    func duplicatesAreFoundInDatabase() async throws {
      try await TestStorage.with { storage in
        history.pageSize = 5
        defer { history.pageSize = 200 }
        history.add(TestStorage.text("needle"))
        for index in 0..<30 {
          history.add(TestStorage.text("filler \(index)"))
        }
        history.unloadExtraPages()

        let again = history.add(TestStorage.text("needle"))
        #expect(again.item.numberOfCopies == 2)
        #expect(storage.count() == 31)
      }
    }

    @Test("Edited contents replace the stored ones and release their files")
    func editedContentsReplaceFiles() async throws {
      try await TestStorage.with { storage in
        let item = TestStorage.image(TestStorage.png())
        item.contents.append(HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("a".utf8)))
        let decorator = history.add(item)
        #expect(TestStorage.payloadFiles(storage).count == 1)

        decorator.item.contents = [HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("b".utf8))]
        decorator.item.refreshContentFingerprint()
        storage.saveIfNeeded()

        #expect(TestStorage.payloadFiles(storage).isEmpty)
        #expect(decorator.item.text == "b")
        let reloaded = Storage(directory: storage.directory, migratingLegacyStore: false)
        #expect(reloaded.items(where: "1").first?.text == "b")
      }
    }

    @Test("Property changes are saved without an explicit save")
    func changesAreSavedAutomatically() async throws {
      try await TestStorage.with { storage in
        let decorator = history.add(TestStorage.text("foo"))
        decorator.item.title = "renamed"
        decorator.item.pin = "b"
        // The save is scheduled on the main queue.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        let reloaded = Storage(directory: storage.directory, migratingLegacyStore: false).items(where: "1").first
        #expect(reloaded?.title == "renamed")
        #expect(reloaded?.pin == "b")
      }
    }

    @Test("Pending file deletions are completed after a crash")
    func pendingDeletionsAreCompletedOnLaunch() async throws {
      try await TestStorage.with { storage in
        let kept = history.add(TestStorage.image(TestStorage.png()))
        let keptFile = try #require(kept.item.imageContent?.fileName)
        let orphan = try storage.files.write(Data(repeating: 1, count: 10), type: "public.png")
        // As if the app crashed after committing a deletion but before deleting the file. The
        // file still referenced must survive.
        try storage.database.run("INSERT INTO file_deletions(path) VALUES (?)", .text("Payloads/\(orphan)"))
        try storage.database.run("INSERT INTO file_deletions(path) VALUES (?)", .text("Payloads/\(keptFile)"))

        let reopened = Storage(directory: storage.directory, migratingLegacyStore: false)
        #expect(Set(TestStorage.payloadFiles(reopened)) == [keptFile])
        let scalar = try reopened.database.scalar("SELECT count(*) FROM file_deletions")
        #expect(scalar == 0)
      }
    }

    @Test("Orphaned files are removed once old enough")
    func orphansAreRemoved() async throws {
      try await TestStorage.with { storage in
        let kept = history.add(TestStorage.image(TestStorage.png()))
        _ = try storage.files.write(Data(repeating: 1, count: 10), type: "public.png")
        _ = try storage.files.write(Data(repeating: 2, count: 10), type: "public.png", in: .thumbnails)

        // Files of copies being stored right now are left alone.
        #expect(storage.removeOrphanedFiles() == 0)
        #expect(storage.removeOrphanedFiles(minimumAge: 0) == 2)
        #expect(TestStorage.payloadFiles(storage) == [kept.item.imageContent?.fileName])
        #expect(kept.item.imageData != nil)
      }
    }

    @Test("Pasting a stored image writes the original representation")
    func pastingWritesOriginal() async throws {
      try await TestStorage.with { _ in
        let png = TestStorage.png()
        let tiff = NSBitmapImageRep(data: png)!.tiffRepresentation!
        let item = HistoryItem(contents: [
          HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: png),
          HistoryItemContent(type: NSPasteboard.PasteboardType.tiff.rawValue, value: tiff)
        ])
        let decorator = history.add(item)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ClipboardTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        Clipboard(pasteboard: pasteboard).copy(decorator.item)
        #expect(pasteboard.data(forType: .png) == png)
        #expect(pasteboard.data(forType: .tiff) == tiff)
      }
    }

    @Test("Loaded contents stay within the content cache limit")
    func contentCacheIsBounded() async throws {
      try await TestStorage.with { storage in
        let text = String(repeating: "x", count: 512 * 1_024)
        var items: [HistoryItemDecorator] = []
        for index in 0..<30 {
          items.append(history.add(TestStorage.text("\(index) \(text)")))
        }
        for item in items {
          _ = item.item.text
        }

        #expect(storage.cachedContentByteCount <= Storage.contentCacheLimit)
        history.popupDidClose()
        #expect(storage.cachedContentByteCount == 0)
      }
    }

    @Test("Decoded thumbnails stay within the thumbnail cache limit")
    func thumbnailCacheIsBounded() async throws {
      try await TestStorage.with { _ in
        var decorators: [HistoryItemDecorator] = []
        for seed in 0..<40 {
          decorators.append(history.add(TestStorage.image(TestStorage.png(width: 1_600, height: 1_000, seed: UInt64(seed)))))
        }
        await ImageProcessor.shared.waitUntilIdle()
        for decorator in decorators {
          let name = try #require(decorator.item.thumbnailFileName)
          await ThumbnailCache.shared.load(name, fitting: NSSize(width: 340, height: 200), scale: 2)
        }

        #expect(ThumbnailCache.shared.totalCost <= ThumbnailCache.costLimit)
        #expect(ThumbnailCache.shared.count < decorators.count)
      }
    }

    @Test("Closing the popup releases scrolled rows, previews and search results")
    func closingPopupReleasesState() async throws {
      try await TestStorage.with { _ in
        history.pageSize = 50
        defer { history.pageSize = 200 }
        for index in 0..<120 {
          history.add(TestStorage.text("item \(index)"))
        }
        let image = history.add(TestStorage.image(TestStorage.png()))
        history.popupWillOpen()
        history.ensureLoaded(count: 110)
        #expect(history.unpinnedItems.count >= 110)
        #expect(await image.asyncGetPreviewImage() != nil)

        history.popupDidClose()
        #expect(history.unpinnedItems.count == history.idleItemLimit)
        #expect(image.previewImage == nil)

        history.searchQuery = "item 1"
        await history.applySearchQuery()
        #expect(history.unpinnedSearchResultCount > 20)
        history.popupDidClose()
        #expect(history.unpinnedItems.isEmpty)
        #expect(history.unpinnedSearchResultCount == 0)

        history.popupWillOpen()
        await history.applySearchQuery()
        #expect(history.unpinnedSearchResultCount > 20)
      }
    }

    @Test("The image worker service makes thumbnails and previews")
    func imageWorkerService() async throws {
      #expect(XPCImageWorker.isAvailable)
      let worker = XPCImageWorker()
      let png = TestStorage.png(width: 1_600, height: 900)

      guard case .made(let data) = await worker.thumbnail(of: .data(png), maxPixelSize: 720) else {
        Issue.record("No thumbnail")
        return
      }
      let thumbnail = try #require(ImageDownsampler.metadata(of: data))
      #expect(thumbnail.pixelSize == NSSize(width: 720, height: 405))

      let url = FileManager.default.temporaryDirectory.appending(path: "worker-\(UUID().uuidString).png")
      try png.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      // Previews are made from the payload file, which the worker maps.
      guard case .made(let preview) = await worker.preview(of: .file(url), maxPixelSize: 800) else {
        Issue.record("No preview")
        return
      }
      let decoded = try #require(PreviewBitmap.decode(preview))
      #expect(decoded.width == 800 && decoded.height == 450)
      // Lossless: the same pixels as reduced in the app.
      let local = try #require(ImageDownsampler.decode(png, maxPixelSize: 800))
      #expect(local.width == decoded.width && local.height == decoded.height)
      #expect(PreviewBitmap.decode(try #require(PreviewBitmap.encode(local)))?.dataProvider?.data == decoded.dataProvider?.data)
      #expect(PreviewBitmap.decode(Data("CBP1 damaged preview".utf8)) == nil)
    }

    @Test("Items are stored as soon as they are copied")
    func copiesPersistImmediately() async throws {
      try await TestStorage.with { storage in
        history.add(TestStorage.text("persisted"))
        // A second connection, like the app after a crash, sees the commit.
        let other = try SQLiteDatabase(url: storage.databaseURL, readOnly: true)
        let scalar = try other.scalar("SELECT count(*) FROM items WHERE title = 'persisted'")
        #expect(scalar == 1)
      }
    }
  }
}
