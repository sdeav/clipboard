import AppKit

// Makes thumbnails and previews of stored images. Decoding a large image takes memory for its
// full bitmap, which ImageIO keeps cached, so this is done by the image worker service
// (`XPCImageWorker`), one image at a time, and never in the app.
nonisolated protocol ImageWorking: Sendable {
  // PNG of the image reduced to `maxPixelSize` on its longest side, never enlarged.
  func thumbnail(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult
  // `PreviewBitmap` of the image reduced to `maxPixelSize` on its longest side, never enlarged.
  func preview(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult
}

nonisolated enum ThumbnailResult: Sendable, Equatable {
  // PNG-encoded reduced copy.
  case made(Data)
  // The image cannot be read, so it is never tried again.
  case unreadable
  // The worker crashed, hung or could not be launched; the image is tried again next launch.
  case failed
}

// Stands in for the image worker service when it isn't bundled: images are stored and pasted
// as always, and shown as placeholders.
nonisolated struct UnavailableImageWorker: ImageWorking {
  func thumbnail(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult { .failed }
  func preview(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult { .failed }
}

// Makes the thumbnails of stored images once per image and one image at a time, in the
// background. Thumbnails are stored with the item, so that the list never decodes the original
// images. The original images are stored before and regardless of this.
@MainActor
final class ImageProcessor {
  static let shared = ImageProcessor()
  // Longest side of thumbnails: rows are at most 340 points wide on 2x displays.
  static let thumbnailMaxPixelSize = 720

  var worker: any ImageWorking = XPCImageWorker.isAvailable ? XPCImageWorker() : UnavailableImageWorker()

  private var pending: [Int64] = []
  private var processing: Int64?
  // Contents (`HistoryItem.contentFingerprint`) whose thumbnail failed in this session, which
  // are not tried again until relaunch, also when copied again, so that an image crashing the
  // worker doesn't make it crash over and over.
  private(set) var failed: Set<String> = []
  private var task: Task<Void, Never>?
  private var waiters: [CheckedContinuation<Void, Never>] = []
  // Requests waiting for the thumbnail of an item, by row ID.
  private var itemWaiters: [Int64: [CheckedContinuation<Void, Never>]] = [:]

  var isIdle: Bool { task == nil && pending.isEmpty }

  // Has the item's thumbnail made soon, unless it has one or is an image no longer;
  // `urgent` ones, e.g. displayed rows, first.
  func enqueue(_ item: HistoryItem, urgent: Bool = false) {
    guard let id = item.rowID, id != processing, needsThumbnail(item), !hasFailed(item), item.hasImageContent else {
      return
    }

    if let index = pending.firstIndex(of: id) {
      guard urgent else { return }
      pending.remove(at: index)
    }
    if urgent {
      pending.insert(id, at: 0)
    } else {
      pending.append(id)
    }
    startIfNeeded()
  }

  // Has the item's thumbnail made before the others, and waits until it is processed.
  func makeThumbnail(of item: HistoryItem) async {
    enqueue(item, urgent: true)
    guard let id = item.rowID, id == processing || pending.contains(id) else { return }

    await withCheckedContinuation { itemWaiters[id, default: []].append($0) }
  }

  // Waits until every enqueued image is processed, e.g. in tests.
  func waitUntilIdle() async {
    guard !isIdle else { return }

    await withCheckedContinuation { waiters.append($0) }
  }

  // Forgets the failures of this session, e.g. in tests.
  func resetFailures() {
    failed.removeAll()
  }

  func hasFailed(_ item: HistoryItem) -> Bool { failed.contains(failureKey(item)) }

  // Remembers that the worker failed on the item's image, e.g. making its preview.
  func recordFailure(_ item: HistoryItem) {
    failed.insert(failureKey(item))
  }

  private func failureKey(_ item: HistoryItem) -> String {
    item.contentFingerprint.isEmpty ? "row \(item.rowID ?? 0)" : item.contentFingerprint
  }

  private func needsThumbnail(_ item: HistoryItem) -> Bool { item.thumbnailFileName == nil }

  private func startIfNeeded() {
    guard task == nil else { return }

    task = Task { [weak self] in
      while let self, !self.pending.isEmpty {
        await self.processNext()
      }
      self?.didFinish()
    }
  }

  private func didFinish() {
    task = nil
    let itemWaiters = itemWaiters
    self.itemWaiters = [:]
    itemWaiters.values.joined().forEach { $0.resume() }
    let waiters = waiters
    self.waiters = []
    waiters.forEach { $0.resume() }
  }

  private func processNext() async {
    let id = pending.removeFirst()
    defer { itemWaiters.removeValue(forKey: id)?.forEach { $0.resume() } }
    let storage = Storage.shared
    guard let item = storage.item(id: id), needsThumbnail(item), let source = source(of: item) else { return }

    processing = id
    defer { processing = nil }
    let result = await worker.thumbnail(of: source, maxPixelSize: Self.thumbnailMaxPixelSize)

    let thumbnailFileName: String
    switch result {
    case .made(let thumbnail):
      let files = storage.files
      // An empty name records that the image cannot be reduced, so that it isn't tried again.
      thumbnailFileName = await Task.detached(priority: .utility) {
        (try? files.write(thumbnail, type: NSPasteboard.PasteboardType.png.rawValue, in: .thumbnails)) ?? ""
      }.value
    case .unreadable:
      thumbnailFileName = ""
    case .failed:
      failed.insert(failureKey(item))
      return
    }
    // The storage may have been replaced meanwhile, e.g. in tests.
    guard storage === Storage.shared else { return }

    storage.updateImage(ofItem: id, thumbnailFileName: thumbnailFileName)
  }

  // The stored image file, read memory mapped, or the image data of an item not stored.
  func source(of item: HistoryItem) -> ImageSource? {
    if let content = item.imageContent {
      if let url = content.fileURL {
        return .file(url)
      }
      return content.value.map { .data($0) }
    }

    return item.imageData.map { .data($0) }
  }
}

// Decoded thumbnails of the list rows, at most `costLimit` bytes of bitmaps. Rows read them
// from the thumbnail files, so that a row scrolled out of view keeps nothing in memory.
@MainActor
final class ThumbnailCache {
  static let shared = ThumbnailCache()
  static let costLimit = 10 * 1_048_576

  private var cache = BoundedCache<String, NSImage>(costLimit: costLimit)
  // Loads in progress, which further requests for the same thumbnail wait for.
  private var loading: [String: Task<Bool, Never>] = [:]

  var totalCost: Int { cache.totalCost }
  var count: Int { cache.count }

  func cachedImage(_ fileName: String, fitting bounds: NSSize) -> NSImage? {
    cache.value(for: key(fileName, bounds))
  }

  // Decodes the thumbnail in the background, sized like the original image of `originalSize`
  // points fitted into `bounds`, as the thumbnail file itself has lost its resolution.
  // Returns whether it is available.
  @discardableResult
  func load(_ fileName: String, fitting bounds: NSSize, scale: CGFloat, originalSize: NSSize? = nil) async -> Bool {
    let key = key(fileName, bounds)
    guard !cache.contains(key) else { return true }
    if let task = loading[key] {
      return await task.value
    }
    guard let url = Storage.shared.files.url(of: fileName, in: .thumbnails) else { return false }

    let task = Task<Bool, Never> {
      let decoded = await Task.detached(priority: .userInitiated) {
        autoreleasepool { () -> ImageDownsampler.Decoded? in
          guard let data = try? Data(contentsOf: url),
                let thumbnail = ImageDownsampler.metadata(of: data) else {
            return nil
          }

          let size = ImageDownsampler.fittedSize(originalSize ?? thumbnail.pointSize, in: bounds)
          let pixels = Int((max(size.width, size.height) * max(scale, 1)).rounded(.up))
          return ImageDownsampler.decodeForDisplay(data, maxPixelSize: max(pixels, 1)).map {
            ImageDownsampler.Decoded(cgImage: $0, size: size)
          }
        }
      }.value
      guard let decoded else { return false }

      self.cache.insert(decoded.image, for: key, cost: decoded.cgImage.bytesPerRow * decoded.cgImage.height)
      return true
    }
    loading[key] = task
    let isLoaded = await task.value
    loading[key] = nil
    return isLoaded
  }

  func removeAll() {
    cache.removeAll()
  }

  private func key(_ fileName: String, _ bounds: NSSize) -> String {
    "\(fileName)@\(Int(bounds.width))x\(Int(bounds.height))"
  }
}

// The preview of the image shown in the preview panel, sized for the panel. It is decoded from
// the thumbnail when that is large enough, else from a `PreviewBitmap` of the panel's size that
// the image worker makes once and that is kept in `PayloadStore.Folder.previews`, so that
// previews seen before are shown without the worker. Only the preview displayed is decoded.
@MainActor
@Observable
final class PreviewImageLoader {
  static let shared = PreviewImageLoader()
  // Previews the worker has to make are requested once the selection rested this long, so
  // that skipping through the list doesn't have the worker decode every image passed. Previews
  // stored before are read right away. Variable for tests.
  static var debounce: Duration = .milliseconds(100)
  // Previews are made with their longest side rounded up to a multiple of this, so that small
  // changes of the panel's size reuse them.
  static let pixelStep = 256
  // Disk space of the previews; the least recently shown ones are removed beyond it.
  nonisolated static let diskLimit: Int64 = 128 * 1_048_576

  struct Preview {
    let item: HistoryItem
    let image: NSImage
    // Longest side of the decoded image.
    let pixels: Int
  }

  private(set) var current: Preview?
  // Changes when previews are dropped by `release`, e.g. when the popup closes, so that a
  // preview panel still displayed requests its preview again rather than wait forever.
  private(set) var revision = 0

  @ObservationIgnored private var loading: (item: HistoryItem, pixels: Int, task: Task<NSImage?, Never>)?
  // The preview the worker is making. Previews are made one at a time, so that requests made
  // while skipping through the list don't queue up in the worker.
  @ObservationIgnored private var generating: Task<Data?, Never>?
  // Counts for tests.
  @ObservationIgnored private(set) var workerRequests = 0
  @ObservationIgnored private(set) var decodes = 0

  func image(for item: HistoryItem) -> NSImage? {
    current?.item === item ? current?.image : nil
  }

  // Returns the preview of the item fitting `bounds` points at `scale` pixels per point. Nil
  // when the image cannot be read, or when another preview was requested meanwhile.
  func load(_ item: HistoryItem, fitting bounds: NSSize, scale: CGFloat) async -> NSImage? {
    guard item.hasImageContent else { return nil }

    let pixels = Self.pixels(for: item.imageMetadata, fitting: bounds, scale: scale)
    if let current, current.item === item {
      if current.pixels >= pixels {
        return current.image
      }
    } else {
      // The preview shown before is released before the next one is decoded.
      current = nil
    }
    if let loading, loading.item === item, loading.pixels >= pixels {
      return await loading.task.value
    }

    loading?.task.cancel()
    let task = Task { await make(item, pixels: pixels, bounds: bounds, scale: scale) }
    loading = (item, pixels, task)
    let image = await task.value
    if loading?.task == task {
      loading = nil
    }
    return image
  }

  // Drops the preview, e.g. when the popup closes, or only when it is the item's.
  func release(_ item: HistoryItem? = nil) {
    if let item {
      guard current?.item === item || loading?.item === item else { return }
    }
    loading?.task.cancel()
    loading = nil
    current = nil
    revision += 1
  }

  // Pixels on the longest side of the image fitted into `bounds`, enlarged like the preview
  // panel displays it, but never more than the image has.
  static func pixels(for metadata: ImageDownsampler.Metadata?, fitting bounds: NSSize, scale: CGFloat) -> Int {
    let scale = max(scale, 1)
    guard let metadata, metadata.pixelSize.width > 0, metadata.pixelSize.height > 0 else {
      return max(Int((max(bounds.width, bounds.height) * scale).rounded(.up)), 1)
    }

    let size = metadata.pixelSize
    let ratio = min(bounds.width / size.width, bounds.height / size.height)
    let longestSide = Int(max(size.width, size.height))
    return min(max(Int((max(size.width, size.height) * ratio * scale).rounded(.up)), 1), longestSide)
  }

  // Longest side of the preview file made for `pixels`.
  static func previewPixels(_ pixels: Int, metadata: ImageDownsampler.Metadata?) -> Int {
    let rounded = (pixels + pixelStep - 1) / pixelStep * pixelStep
    guard let metadata else { return rounded }

    return min(rounded, Int(max(metadata.pixelSize.width, metadata.pixelSize.height)))
  }

  // Longest side of the thumbnail, which is the whole image when that is small.
  static func thumbnailPixels(metadata: ImageDownsampler.Metadata?) -> Int {
    let longestSide = metadata.map { Int(max($0.pixelSize.width, $0.pixelSize.height)) } ?? ImageProcessor.thumbnailMaxPixelSize
    return min(ImageProcessor.thumbnailMaxPixelSize, longestSide)
  }

  private func make(_ item: HistoryItem, pixels: Int, bounds: NSSize, scale: CGFloat) async -> NSImage? {
    let files = Storage.shared.files
    let metadata = item.imageMetadata
    // Previews are stored by the name of the thumbnail, so an image stored before it had one,
    // e.g. while the worker failed, has it made first; else its preview would be made by the
    // worker every time it is shown.
    if item.thumbnailFileName == nil {
      await ImageProcessor.shared.makeThumbnail(of: item)
      guard !Task.isCancelled else { return nil }
    }
    // An empty name records that the image cannot be read.
    guard item.thumbnailFileName != "" else { return nil }

    let data: Data?
    let decodedPixels: Int
    let isThumbnail: Bool
    if let thumbnail = item.thumbnailFileName, pixels <= Self.thumbnailPixels(metadata: metadata) {
      isThumbnail = true
      decodedPixels = Self.thumbnailPixels(metadata: metadata)
      data = await Task.detached(priority: .userInitiated) { files.read(thumbnail, in: .thumbnails) }.value
    } else {
      isThumbnail = false
      decodedPixels = Self.previewPixels(pixels, metadata: metadata)
      let name = item.thumbnailFileName.map { PayloadStore.previewName(of: $0, pixels: decodedPixels) }
      if let name, let cached = await Task.detached(priority: .userInitiated, operation: {
        files.read(name, in: .previews).map { data in
          files.touchPreview(name)
          return data
        }
      }).value {
        data = cached
      } else {
        data = await generate(item, pixels: decodedPixels, name: name)
      }
    }
    guard let data, !Task.isCancelled else { return nil }

    decodes += 1
    let decoded = await Task.detached(priority: .userInitiated) {
      autoreleasepool {
        let cgImage = isThumbnail
          ? ImageDownsampler.decodeForDisplay(data, maxPixelSize: decodedPixels)
          : PreviewBitmap.decode(data)
        return cgImage.map { cgImage in
          let pixelSize = NSSize(width: CGFloat(cgImage.width) / max(scale, 1), height: CGFloat(cgImage.height) / max(scale, 1))
          let size = ImageDownsampler.fittedSize(metadata?.pointSize ?? pixelSize, in: bounds)
          return ImageDownsampler.Decoded(cgImage: cgImage, size: size)
        }
      }
    }.value
    guard let decoded, !Task.isCancelled else { return nil }

    let image = decoded.image
    current = Preview(item: item, image: image, pixels: max(decoded.cgImage.width, decoded.cgImage.height))
    return image
  }

  // Has the worker make the preview once the selection rested, after the preview it is making,
  // and stores it as `name`.
  private func generate(_ item: HistoryItem, pixels: Int, name: String?) async -> Data? {
    try? await Task.sleep(for: Self.debounce)
    while let generating {
      _ = await generating.value
    }
    let files = Storage.shared.files
    guard !Task.isCancelled, !ImageProcessor.shared.hasFailed(item),
          let source = ImageProcessor.shared.source(of: item) else {
      return nil
    }
    // Made for a request skipped meanwhile.
    if let name, let data = files.read(name, in: .previews) {
      return data
    }

    workerRequests += 1
    let worker = ImageProcessor.shared.worker
    let task = Task { () -> Data? in
      defer { generating = nil }
      switch await worker.preview(of: source, maxPixelSize: pixels) {
      case .made(let data):
        // Stored even when no longer displayed, for when it is shown again.
        if let name {
          await Task.detached(priority: .utility) { try? files.write(data, named: name, in: .previews) }.value
          Task.detached(priority: .background) { files.trimPreviews(toByteLimit: Self.diskLimit) }
        }
        return data
      case .unreadable:
        return nil
      case .failed:
        ImageProcessor.shared.recordFailure(item)
        return nil
      }
    }
    generating = task
    return await task.value
  }
}
