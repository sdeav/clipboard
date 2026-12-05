import AppKit.NSWorkspace
import Defaults
import Foundation
import Observation
import Sauce

@Observable
class HistoryItemDecorator: Identifiable, Hashable, HasVisibility {
  private static let previewMaxParagraphSize = 10_000

  static func == (lhs: HistoryItemDecorator, rhs: HistoryItemDecorator) -> Bool {
    return lhs.id == rhs.id
  }

  // Space for the image in the preview panel, estimated from the popup's size, for when the
  // panel isn't laid out; `PreviewItemView` measures it.
  static var previewImageSize: NSSize {
    let screen = NSScreen.forPopup?.visibleFrame.size ?? NSSize(width: 2048, height: 1536)
    let window = Defaults[.windowSize]
    let metrics = UIMetrics(scale: Defaults[.uiScale])
    let width = min(max(window.width, 1), screen.width)
    let panelWidth = PreviewController.clampedWidth(
      Defaults[.previewWidth],
      totalWidth: width,
      minimumListWidth: metrics.minimumListWidth,
      minimumPreviewWidth: metrics.minimumPreviewWidth
    )
    return NSSize(
      width: max(panelWidth - 2 * metrics.rowHorizontalPadding, 1),
      height: min(max(window.height, 1), screen.height)
    )
  }
  // Narrower than the list, so that the title and subtitle fit beside even wide images.
  static var thumbnailImageSize: NSSize { NSSize(width: 160, height: Defaults[.imageMaxHeight]) }
  // Pixels per point of the display, so that reduced images stay sharp on Retina displays.
  static var displayScale: CGFloat { NSScreen.forPopup?.backingScaleFactor ?? 2 }

  let id = UUID()

  var title: String = ""
  var attributedTitle: AttributedString?

  var isVisible: Bool = true
  var selectionIndex: Int = -1
  var isSelected: Bool {
    return selectionIndex != -1
  }
  var shortcuts: [KeyShortcut] = []

  var application: String? {
    if item.isFromUniversalClipboard {
      return "iCloud"
    }

    guard let bundle = item.application else {
      return nil
    }
    if let name = Self.applicationNames[bundle] {
      return name
    }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
      return nil
    }

    let name = url.deletingPathExtension().lastPathComponent
    Self.applicationNames[bundle] = name
    return name
  }

  // Names of the applications found, as looking them up takes a while and every row's subtitle
  // shows one; applications not found are looked up again.
  private static var applicationNames: [String: String] = [:]

  // Secondary line in the list: pixel dimensions of images, source application and time of
  // the last copy, or the first line of a snippet's content.
  var subtitle: String {
    if let snippet {
      return Self.snippetSubtitle(snippet)
    }

    let dimensions = hasImage ? imageMetadata?.pixelSize : nil
    return HistoryItemSubtitle.make(dimensions: dimensions, application: application, copiedAt: item.lastCopiedAt)
  }

  // Set for rows of snippets, whose `item` is a transient copy of the snippet's text
  // that is never inserted into the history.
  private(set) var snippet: Snippet?
  var isSnippet: Bool { snippet != nil }

  // Checks content types instead of decoding the image.
  var hasImage: Bool { item.hasImageContent }
  var hasFileURLs: Bool { !item.fileURLs.isEmpty }
  var hasPlainText: Bool { item.text != nil }
  // Checks for the data rather than parsing it, as parsing HTML loads WebKit.
  var hasRichText: Bool { item.rtfData != nil || item.htmlData != nil }

  // Reduced copy of the image for the preview, only kept for the item shown in the preview
  // (see `PreviewImageLoader`). The full-size image is never decoded; pasting uses the stored
  // data.
  var previewImage: NSImage? { PreviewImageLoader.shared.image(for: item) }
  // Reduced copy for the list row, from the thumbnail file made once the image is stored.
  // It is cached by `ThumbnailCache`, so that rows scrolled out of view keep nothing.
  var thumbnailImage: NSImage? {
    _ = thumbnailRevision
    guard hasImage, let fileName = item.thumbnailFileName, !fileName.isEmpty else { return nil }

    return ThumbnailCache.shared.cachedImage(fileName, fitting: Self.thumbnailImageSize)
  }
  private var thumbnailRevision = 0
  @ObservationIgnored
  private var isLoadingThumbnail = false
  @ObservationIgnored
  private var isAwaitingThumbnail = false

  // Stored with the item, so neither needs the image to be decoded.
  var imageMetadata: ImageDownsampler.Metadata? { item.imageMetadata }
  var imageByteCount: Int? { item.imageByteCount }

  // Contents are only read when a row or preview needs them, so that loading a page of
  // items reads nothing but the item rows from the database.
  var applicationImage: ApplicationImage {
    if let cachedApplicationImage {
      return cachedApplicationImage
    }

    let image = ApplicationImageCache.shared.getImage(item: item)
    cachedApplicationImage = image
    return image
  }

  var previewText: SizedString {
    _ = previewTextRevision
    if let cachedPreviewText {
      return cachedPreviewText
    }

    let text = withObservationTracking {
      SizedString(item.previewableText, maxParagraphBytes: Self.previewMaxParagraphSize)
    } onChange: { [weak self] in
      DispatchQueue.main.async { [weak self] in
        self?.cachedPreviewText = nil
        self?.previewTextRevision += 1
      }
    }
    cachedPreviewText = text
    return text
  }

  private var previewTextRevision = 0
  @ObservationIgnored
  private var cachedPreviewText: SizedString?
  @ObservationIgnored
  private var cachedApplicationImage: ApplicationImage?

  var imageSize: String? {
    imageByteCount.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
  }

  // Pixel dimensions as captured, e.g. "5030×3080", followed by the scale of images with
  // more pixels than points, such as screenshots of Retina displays: "5030×3080 (@2x)".
  var imageDimensions: String? {
    guard let imageMetadata else { return nil }

    let size = "\(Int(imageMetadata.pixelSize.width))×\(Int(imageMetadata.pixelSize.height))"
    let scale = imageMetadata.scale
    guard scale > 1 else { return size }

    return "\(size) (@\(String(format: "%g", Double(scale)))x)"
  }

  // 10k characters seems to be more than enough on large displays
  var text: String { previewText.string.shortened(to: 10_000) }

  var isPinned: Bool { item.pin != nil }
  var isUnpinned: Bool { item.pin == nil }

  func hash(into hasher: inout Hasher) {
    // We need to hash title and attributedTitle, so SwiftUI knows it needs to update the view if they chage
    hasher.combine(id)
    hasher.combine(title)
    hasher.combine(attributedTitle)
  }

  let item: HistoryItem

  var multiSelectionIndex: Int? {
    guard selectionIndex >= 0, AppState.shared.navigator.isMultiSelectInProgress else {
      return nil
    }
    return selectionIndex
  }

  // Describe the complete item independently of its potentially truncated visual content.
  var accessibilityLabel: String {
    var parts: [String] = []
    if hasImage, let size = imageMetadata?.pixelSize {
      parts.append(
        String(
          format: NSLocalizedString("history_item_image_accessibility_label_no_app", comment: ""),
          Int(size.width),
          Int(size.height)
        )
      )
    } else {
      parts.append(title)
    }
    if let application = application {
      parts.append(application)
    }
    if isPinned {
      parts.append(NSLocalizedString("history_item_pinned_accessibility_value", comment: ""))
    }
    if isSnippet {
      parts.append(NSLocalizedString("snippet_label", comment: ""))
    }
    if let index = multiSelectionIndex {
      parts.append(
        String(
          format: NSLocalizedString("history_item_selected_accessibility_value", comment: ""),
          index + 1,
          AppState.shared.navigator.selection.count
        )
      )
    }
    return parts.joined(separator: ", ")
  }

  convenience init(snippet: Snippet) {
    let item = HistoryItem(contents: [
      HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(snippet.content.utf8)),
      // Keeps pasting a snippet from adding it to the history again.
      HistoryItemContent(type: NSPasteboard.PasteboardType.snippet.rawValue, value: Data())
    ])
    item.title = snippet.name
    item.firstCopiedAt = snippet.createdAt
    item.lastCopiedAt = snippet.updatedAt
    self.init(item)
    self.snippet = snippet
  }

  static func snippetSubtitle(_ snippet: Snippet) -> String {
    let firstLine = snippet.content
      .split(whereSeparator: \.isNewline)
      .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
      .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    let label = NSLocalizedString("snippet_label", comment: "")
    return firstLine.isEmpty ? label : "\(label) · \(firstLine.shortened(to: 100))"
  }

  init(_ item: HistoryItem, shortcuts: [KeyShortcut] = []) {
    self.item = item
    self.shortcuts = shortcuts
    self.title = item.title

    synchronizeItemPin()
    synchronizeItemTitle()
  }

  // Loads the thumbnail into the cache, or has it made when the item has none yet.
  @MainActor
  func ensureThumbnailImage() {
    guard hasImage, !isLoadingThumbnail else { return }

    guard let fileName = item.thumbnailFileName else {
      // The row keeps its placeholder when the thumbnail failed in this session.
      guard !ImageProcessor.shared.hasFailed(item) else { return }

      ImageProcessor.shared.enqueue(item, urgent: true)
      // The row is updated once the thumbnail file is set.
      guard !isAwaitingThumbnail else { return }

      isAwaitingThumbnail = true
      _ = withObservationTracking { item.thumbnailFileName } onChange: { [weak self] in
        DispatchQueue.main.async {
          self?.isAwaitingThumbnail = false
          self?.ensureThumbnailImage()
        }
      }
      return
    }
    guard !fileName.isEmpty, ThumbnailCache.shared.cachedImage(fileName, fitting: Self.thumbnailImageSize) == nil else {
      return
    }

    isLoadingThumbnail = true
    let bounds = Self.thumbnailImageSize
    let scale = Self.displayScale
    let originalSize = item.imageMetadata?.pointSize
    Task { [weak self] in
      let isLoaded = await ThumbnailCache.shared.load(fileName, fitting: bounds, scale: scale, originalSize: originalSize)
      guard let self else { return }

      isLoadingThumbnail = false
      if isLoaded {
        thumbnailRevision += 1
      }
    }
  }

  @MainActor
  func ensurePreviewImage() {
    guard hasImage else { return }

    Task { _ = await asyncGetPreviewImage() }
  }

  // The preview image fitting `bounds`, the space for it in the preview panel.
  @MainActor
  func asyncGetPreviewImage(fitting bounds: NSSize = previewImageSize) async -> NSImage? {
    await PreviewImageLoader.shared.load(item, fitting: bounds, scale: Self.displayScale)
  }

  // Drops the preview image of the item last shown in the preview, e.g. when the popup closes.
  @MainActor
  static func releasePreviewImages() {
    PreviewImageLoader.shared.release()
  }

  @MainActor
  func cleanupImages() {
    PreviewImageLoader.shared.release(item)
    releasePreviewText()
  }

  // Drops the preview text, which may hold a large text, e.g. when the popup closes.
  func releasePreviewText() {
    cachedPreviewText = nil
  }

  func highlight(_ query: String, _ ranges: [Range<String.Index>]) {
    guard !query.isEmpty, !title.isEmpty else {
      attributedTitle = nil
      return
    }

    var attributedString = AttributedString(title.shortened(to: 500))
    for range in ranges {
      if let lowerBound = AttributedString.Index(range.lowerBound, within: attributedString),
         let upperBound = AttributedString.Index(range.upperBound, within: attributedString) {
        // Emphasis rather than a concrete font, so the highlight takes the size of the
        // title font it is displayed with and follows UI scale changes immediately.
        switch Defaults[.highlightMatch] {
        case .bold:
          attributedString[lowerBound..<upperBound].inlinePresentationIntent = .stronglyEmphasized
        case .italic:
          attributedString[lowerBound..<upperBound].inlinePresentationIntent = .emphasized
        case .underline:
          attributedString[lowerBound..<upperBound].underlineStyle = .single
        default:
          attributedString[lowerBound..<upperBound].backgroundColor = .findHighlightColor
          attributedString[lowerBound..<upperBound].foregroundColor = .black
        }
      }
    }

    attributedTitle = attributedString
  }

  private func synchronizeItemPin() {
    _ = withObservationTracking {
      item.pin
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        if let pin = self.item.pin {
          self.shortcuts = KeyShortcut.create(character: pin)
        }
        // History assigns numeric shortcuts when unpinning. Preserve them when
        // this observation callback runs after the history has been updated.
        self.synchronizeItemPin()
      }
    }
  }

  private func synchronizeItemTitle() {
    _ = withObservationTracking {
      item.title
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        self.title = self.item.title
        self.synchronizeItemTitle()
      }
    }
  }
}
