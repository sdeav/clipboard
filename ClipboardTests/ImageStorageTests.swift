import AppKit
import Foundation
import Testing
@testable import Clipboard

// Image dimensions, reduced images and the lossless storage of TIFF data.
struct ImageDownsamplerTests {
  // A Retina screenshot: 144 dpi, so it is half as large in points as in pixels.
  static let screenshot = MemoryProbe.screenshotPNG(width: 1_206, height: 744, variant: 7)

  @Test("Reads pixel dimensions and HiDPI scale without decoding")
  func metadataOfRetinaScreenshot() throws {
    let metadata = try #require(ImageDownsampler.metadata(of: Self.screenshot))
    #expect(metadata.pixelSize == NSSize(width: 1_206, height: 744))
    #expect(metadata.pointSize == NSSize(width: 603, height: 372))
    #expect(metadata.scale == 2)
    // The same as AppKit reports after decoding.
    let image = try #require(NSImage(data: Self.screenshot))
    #expect(image.size == metadata.pointSize)
  }

  @Test("Reports the largest representation of a TIFF")
  func metadataOfMultipleRepresentations() throws {
    let small = try #require(NSBitmapImageRep(data: MemoryProbe.screenshotPNG(width: 64, height: 64, variant: 1)))
    let large = try #require(NSBitmapImageRep(data: MemoryProbe.screenshotPNG(width: 512, height: 256, variant: 2)))
    let tiff = try #require(NSBitmapImageRep.tiffRepresentationOfImageReps(in: [small, large], using: .none, factor: 0))
    let metadata = try #require(ImageDownsampler.metadata(of: tiff))
    #expect(metadata.pixelSize == NSSize(width: 512, height: 256))
    #expect(metadata.index == 1)
  }

  @Test("Decodes images reduced to the bounds at the display scale")
  func decodeReduced() throws {
    let decoded = try #require(ImageDownsampler.decode(Self.screenshot, fitting: NSSize(width: 340, height: 40), scale: 2))
    let fitted = ImageDownsampler.fittedSize(NSSize(width: 603, height: 372), in: NSSize(width: 340, height: 40))
    #expect(decoded.size == fitted)
    #expect(abs(CGFloat(decoded.cgImage.height) - fitted.height * 2) <= 1)
    #expect(abs(CGFloat(decoded.cgImage.width) - fitted.width * 2) <= 1)
  }

  @Test("Never enlarges images")
  func decodeSmall() throws {
    let decoded = try #require(ImageDownsampler.decode(Self.screenshot, fitting: NSSize(width: 4_000, height: 4_000), scale: 2))
    #expect(decoded.size == NSSize(width: 603, height: 372))
    #expect(decoded.cgImage.width == 1_206)
  }

  @Test("Returns nil for data that isn't an image")
  func notAnImage() {
    #expect(ImageDownsampler.metadata(of: Data("foo".utf8)) == nil)
    #expect(ImageDownsampler.decode(Data("foo".utf8), fitting: NSSize(width: 10, height: 10), scale: 2) == nil)
  }
}

struct TIFFCompressorTests {
  static func uncompressedTIFF(width: Int = 600, height: Int = 400) throws -> Data {
    let rep = try #require(NSBitmapImageRep(data: MemoryProbe.screenshotPNG(width: width, height: height, variant: 3)))
    return try #require(rep.tiffRepresentation(using: .none, factor: 0))
  }

  @Test("Compresses uncompressed TIFF data losslessly")
  func compressesLosslessly() throws {
    let tiff = try Self.uncompressedTIFF()
    let compressed = try #require(TIFFCompressor.compressed(tiff))
    #expect(compressed.count < tiff.count / 2)

    let original = try #require(NSBitmapImageRep(data: tiff))
    let decoded = try #require(NSBitmapImageRep(data: compressed))
    #expect(decoded.pixelsWide == original.pixelsWide)
    #expect(decoded.pixelsHigh == original.pixelsHigh)
    #expect(decoded.size == original.size)
    #expect(
      Data(bytes: try #require(decoded.bitmapData), count: decoded.bytesPerPlane)
        == Data(bytes: try #require(original.bitmapData), count: original.bytesPerPlane)
    )
  }

  @Test("Keeps every representation")
  func keepsRepresentations() throws {
    let reps = try [600, 300, 64].map { size in
      try #require(NSBitmapImageRep(data: MemoryProbe.screenshotPNG(width: size, height: size, variant: size)))
    }
    let tiff = try #require(NSBitmapImageRep.tiffRepresentationOfImageReps(in: reps, using: .none, factor: 0))
    let compressed = try #require(TIFFCompressor.compressed(tiff))
    let decoded = NSBitmapImageRep.imageReps(with: compressed).compactMap { $0 as? NSBitmapImageRep }
    #expect(decoded.map(\.pixelsWide) == [600, 300, 64])
  }

  @Test("Leaves compressed, small and invalid data alone")
  func leavesOtherData() throws {
    let tiff = try Self.uncompressedTIFF()
    let compressed = try #require(TIFFCompressor.compressed(tiff))
    #expect(TIFFCompressor.compressed(compressed) == nil)
    #expect(TIFFCompressor.compressed(try Self.uncompressedTIFF(width: 100, height: 100)) == nil)
    #expect(TIFFCompressor.compressed(Data(count: TIFFCompressor.minimumByteCount)) == nil)
  }
}

extension SharedStateTests {
  @MainActor
  final class ImageStorageTests {
    init() {
      History.shared.clearAll()
    }

    deinit {
      SharedStateTests.onMainActor {
        History.shared.clearAll()
      }
    }

    private func insertItem(_ contents: [HistoryItemContent]) throws -> HistoryItem {
      let item = HistoryItem(contents: contents)
      item.refreshContentFingerprint()
      try Storage.shared.insert(item)
      return item
    }

    @Test("Compresses stored TIFF images")
    func compressStoredTIFFImages() async throws {
      let tiff = try TIFFCompressorTests.uncompressedTIFF()
      let item = try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.tiff.rawValue, value: tiff),
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("foo".utf8))
      ])
      let fingerprint = item.contentFingerprint

      #expect(try await Storage.shared.compressStoredTIFFImages() == 1)
      let stored = try #require(item.imageData)
      #expect(stored == TIFFCompressor.compressed(tiff))
      #expect(item.text == "foo")
      #expect(item.contentFingerprint != fingerprint)
      // Copying the same image again is recognized as a duplicate.
      let copy = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.tiff.rawValue, value: stored),
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("foo".utf8))
      ])
      copy.refreshContentFingerprint()
      #expect(copy.contentFingerprint == item.contentFingerprint)

      #expect(try await Storage.shared.compressStoredTIFFImages() == 0)
    }

    @Test("Answers content type questions from the fingerprint")
    func typesFromFingerprint() throws {
      let image = try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: ImageDownsamplerTests.screenshot)
      ])
      let text = try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("a|b=c".utf8))
      ])
      let remote = try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("remote".utf8)),
        HistoryItemContent(type: NSPasteboard.PasteboardType.universalClipboard.rawValue, value: Data())
      ])

      #expect(ContentFingerprint.types(image.contentFingerprint) == [NSPasteboard.PasteboardType.png.rawValue])
      #expect(image.hasImageContent)
      #expect(!image.isFromUniversalClipboard)
      #expect(!text.hasImageContent)
      #expect(!remote.hasImageContent)
      #expect(remote.isFromUniversalClipboard)
      #expect(remote.universalClipboard)
    }

    @Test("Shows dimensions and size of images in the preview")
    func previewMetadata() async throws {
      let decorator = HistoryItemDecorator(try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: ImageDownsamplerTests.screenshot)
      ]))
      #expect(decorator.previewImage == nil)
      #expect(decorator.imageDimensions == "1206×744 (@2x)")
      #expect(decorator.imageByteCount == ImageDownsamplerTests.screenshot.count)

      let image = try #require(await decorator.asyncGetPreviewImage())
      #expect(image.size == ImageDownsampler.fittedSize(
        NSSize(width: 603, height: 372), in: HistoryItemDecorator.previewImageSize
      ))
      #expect(decorator.imageSize == ByteCountFormatter.string(
        fromByteCount: Int64(ImageDownsamplerTests.screenshot.count), countStyle: .file
      ))
      #expect(decorator.accessibilityLabel.contains("1206"))
    }

    @Test("Keeps only the preview image of the item last previewed")
    func onePreviewImage() async throws {
      let png = HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: ImageDownsamplerTests.screenshot)
      let first = HistoryItemDecorator(try insertItem([png]))
      let second = HistoryItemDecorator(try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.tiff.rawValue, value: TIFFCompressorTests.uncompressedTIFF())
      ]))

      #expect(await first.asyncGetPreviewImage() != nil)
      #expect(await second.asyncGetPreviewImage() != nil)
      #expect(first.previewImage == nil)
      #expect(second.previewImage != nil)

      HistoryItemDecorator.releasePreviewImages()
      #expect(second.previewImage == nil)
      #expect(await second.asyncGetPreviewImage() != nil)
    }

    @Test("Reloads a stored thumbnail after the cache is cleared")
    func reloadsThumbnail() async throws {
      let decorator = HistoryItemDecorator(try insertItem([
        HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: ImageDownsamplerTests.screenshot)
      ]))
      ImageProcessor.shared.enqueue(decorator.item)
      await ImageProcessor.shared.waitUntilIdle()
      let fileName = try #require(decorator.item.thumbnailFileName)
      let bounds = HistoryItemDecorator.thumbnailImageSize
      let scale = HistoryItemDecorator.displayScale

      #expect(await ThumbnailCache.shared.load(fileName, fitting: bounds, scale: scale))
      let size = try #require(decorator.thumbnailImage).size
      ThumbnailCache.shared.removeAll()
      #expect(decorator.thumbnailImage == nil)

      let url = try #require(Storage.shared.files.url(of: fileName, in: .thumbnails))
      #expect(FileManager.default.fileExists(atPath: url.path))
      #expect(await ThumbnailCache.shared.load(fileName, fitting: bounds, scale: scale))
      #expect(decorator.thumbnailImage?.size == size)
    }

    @Test("Stored items release loaded contents and keep observing title changes")
    func releasesLoadedContents() async throws {
      let content = HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("reloaded".utf8))
      let item = try insertItem([content])
      item.title = "reloaded"
      item.pin = "b"
      Storage.shared.saveIfNeeded()
      let decorator = HistoryItemDecorator(item)

      weak var loaded: HistoryItemContent?
      do {
        let original = try #require(decorator.item.contents.first)
        loaded = original
        #expect(original == content)
      }
      #expect(loaded == nil)
      #expect(decorator.item.contents == [content])
      #expect(decorator.item.text == "reloaded")
      #expect(decorator.isPinned)

      decorator.item.title = "renamed"
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
      #expect(decorator.title == "renamed")
    }
  }
}

// Space of the database file, measured on a temporary on-disk store.
@MainActor
struct StorageSpaceTests {
  @Test("Returns the space of deleted items to the file system")
  func reclaimUnusedSpace() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "StorageSpaceTests-\(UUID().uuidString)")
    let store = Storage(directory: directory, migratingLegacyStore: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    let textType = NSPasteboard.PasteboardType.string.rawValue
    let kept = HistoryItem(contents: [HistoryItemContent(type: textType, value: Data("kept".utf8))])
    kept.title = "kept"
    try store.insert(kept)
    let keptID = try #require(kept.rowID)

    // Inline text below the file threshold fills database pages.
    let bytes = Data(repeating: 0x61, count: 1_000_000)
    var ids: [Int64] = []
    for _ in 0..<20 {
      let large = HistoryItem(contents: [HistoryItemContent(type: textType, value: bytes)])
      try store.insert(large)
      ids.append(try #require(large.rowID))
    }
    try store.deleteItems(ids)
    try store.database.execute("PRAGMA wal_checkpoint(TRUNCATE)")

    let before = try Self.databaseSize(store.databaseURL)
    let reclaimed = store.reclaimUnusedSpace()
    let after = try Self.databaseSize(store.databaseURL)
    print("STORAGE|reclaim|database before \(before) after \(after) reclaimed \(reclaimed)")
    #expect(before > 15_000_000)
    #expect(after < 2_000_000)
    #expect(reclaimed > 19_000_000 && reclaimed <= before - after)

    #expect(store.items(where: "1").map(\.title) == ["kept"])
    #expect(store.contents(ofItem: keptID).map(\.value) == [Data("kept".utf8)])
    #expect(store.reclaimUnusedSpace() == 0)
  }

  private static func databaseSize(_ url: URL) throws -> Int64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require(attributes[.size] as? NSNumber).int64Value
  }
}
