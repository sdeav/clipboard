import AppKit
import CryptoKit
import Defaults
import Sauce

@Observable
final class HistoryItem {
  @MainActor
  static var supportedPins: Set<String> {
    // "a" reserved for select all
    // "q" reserved for quit
    // "v" reserved for paste
    // "w" reserved for close window
    // "z" reserved for undo/redo
    // "," reserved for preferences
    // "`" reserved for cycling through windows
    var keys = Set([
      "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l",
      "m", "n", "o", "p", "r", "s", "t", "u", "x", "y",
      "[", "]", ";", "'", ".", "/", "-", "=", "\\"
    ])

    if let deleteKey = KeyChord.deleteKey,
       let character = Sauce.shared.character(for: Int(deleteKey.QWERTYKeyCode), modifiers: .cocoa([])) {
      keys.remove(character)
    }

    if let pinKey = KeyChord.pinKey,
       let character = Sauce.shared.character(for: Int(pinKey.QWERTYKeyCode), modifiers: .cocoa([])) {
      keys.remove(character)
    }
    if let previewKey = KeyChord.previewKey,
       let character = Sauce.shared.character(for: Int(previewKey.QWERTYKeyCode), modifiers: .cocoa([])) {
      keys.remove(character)
    }

    return keys
  }

  // Letters first, then symbols.
  static func sortedPins(_ pins: some Sequence<String>) -> [String] {
    pins.sorted { lhs, rhs in
      let lhsIsLetter = lhs.first?.isLetter ?? false
      let rhsIsLetter = rhs.first?.isLetter ?? false
      return lhsIsLetter == rhsIsLetter ? lhs < rhs : lhsIsLetter
    }
  }

  @MainActor
  static var availablePins: [String] {
    History.shared.availablePins
  }

  @MainActor
  static func availablePins(in items: [HistoryItem]) -> [String] {
    let assignedPins = Set(items.compactMap(\.pin))
    return Array(supportedPins.subtracting(assignedPins))
  }

  @MainActor
  static var randomAvailablePin: String { availablePins.randomElement() ?? "" }

  static let transientTypes: [String] = [
    NSPasteboard.PasteboardType.modified.rawValue,
    NSPasteboard.PasteboardType.fromApp.rawValue,
    NSPasteboard.PasteboardType.linkPresentationMetadata.rawValue,
    NSPasteboard.PasteboardType.customWebKitPasteboardData.rawValue,
    NSPasteboard.PasteboardType.source.rawValue,
    NSPasteboard.PasteboardType.customChromiumWebData.rawValue,
    NSPasteboard.PasteboardType.chromiumSourceUrl.rawValue,
    NSPasteboard.PasteboardType.chromiumSourceToken.rawValue,
    NSPasteboard.PasteboardType.notesRichText.rawValue
  ]
  private static let imageTypes: [NSPasteboard.PasteboardType] = StorageType.images.types

  // Row of the item in the storage, or nil until it is stored.
  @ObservationIgnored
  private(set) var rowID: Int64?
  // The storage holding the item, which loads its contents and saves its changes.
  @ObservationIgnored
  private(set) weak var storage: Storage?

  // Stored properties are saved by the storage once changed, like SwiftData's autosave.
  var application: String? { didSet { didChange() } }
  var firstCopiedAt: Date = Date.now { didSet { didChange() } }
  var lastCopiedAt: Date = Date.now { didSet { didChange() } }
  var numberOfCopies: Int = 1 { didSet { didChange() } }
  var pin: String? { didSet { didChange() } }
  var title = "" { didSet { didChange() } }
  // Keys of the non-transient contents, used to find duplicates without loading every item.
  // See `ContentFingerprint`.
  var contentFingerprint = "" { didSet { didChange() } }

  // Read from the image when it is stored, so that the list and the preview can describe
  // it without decoding it.
  var imageMetadata: ImageDownsampler.Metadata? { didSet { didChange() } }
  var imageByteCount: Int? { didSet { didChange() } }
  // Reduced copy of the image in the payload store, "" when it cannot be made.
  var thumbnailFileName: String? { didSet { didChange() } }

  // Contents of new items and edited contents until they are stored. Stored contents are
  // loaded from the storage on access and only cached within its limits.
  @ObservationIgnored
  private var heldContents: [HistoryItemContent]?
  @ObservationIgnored
  private(set) var hasContentChanges = false

  var contents: [HistoryItemContent] {
    get {
      if let heldContents {
        return heldContents
      }
      guard let rowID, let storage else { return [] }

      return storage.contents(ofItem: rowID).map { content in
        content.item = self
        return content
      }
    }
    set {
      newValue.forEach { $0.item = self }
      heldContents = newValue
      contentsDidChange()
    }
  }

  init(contents: [HistoryItemContent] = []) {
    self.heldContents = contents
    contents.forEach { $0.item = self }
  }

  // An item loaded from the storage.
  init(stored row: StoredItem, storage: Storage) {
    rowID = row.id
    self.storage = storage
    application = row.application
    firstCopiedAt = row.firstCopiedAt
    lastCopiedAt = row.lastCopiedAt
    numberOfCopies = row.numberOfCopies
    pin = row.pin
    title = row.title
    contentFingerprint = row.fingerprint
    imageMetadata = row.imageMetadata
    imageByteCount = row.imageByteCount
    thumbnailFileName = row.thumbnailFileName
  }

  func supersedes(_ item: HistoryItem) -> Bool {
    let keys = Set(fingerprintKeys)
    return item.contents
      .filter { content in
        !Self.transientTypes.contains(content.type)
      }
      .allSatisfy { keys.contains($0.fingerprintKey) }
  }

  func contentsDidChange() {
    hasContentChanges = true
    didChange()
  }

  // Called by the storage once the item and its contents are stored. The contents are
  // released then, e.g. the data of a new screenshot, and loaded again when needed.
  func didStore(rowID: Int64, storage: Storage) {
    self.rowID = rowID
    self.storage = storage
    hasContentChanges = false
    heldContents = nil
  }

  // Called by the storage once the item is removed from it.
  func didDelete() {
    rowID = nil
    hasContentChanges = false
    heldContents = []
  }

  private func didChange() {
    guard rowID != nil else { return }

    storage?.itemDidChange(self)
  }

  static let screenshotTitle = "Screenshot"
  static let imageTitle = "Image"
  // Titles of images named before they were named by their file or the time they were taken,
  // see `Storage.renameImageItems(onlyGeneric:)`.
  static let genericImageTitles: Set<String> = ["", screenshotTitle, imageTitle]
  private static let imageFileExtensions: Set<String> = [
    "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp", "avif", "jp2", "ico", "icns", "svg", "pdf"
  ]
  private static let promisedFileNameType = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-name")

  // Title of a screenshot like the file macOS saves it to, e.g.
  // "Screenshot 2026-12-04 at 6.15.32 PM", in the time format of `locale`.
  static func screenshotTitle(takenAt date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd"
    let day = formatter.string(from: date)
    formatter.setLocalizedDateFormatFromTemplate("jmmss")
    let time = formatter.string(from: date)
      .replacingOccurrences(of: ":", with: ".")
      .replacingOccurrences(of: "\u{202F}", with: " ")
    return "\(screenshotTitle) \(day) at \(time)"
  }

  // Images are named by their kind; their dimensions, source application and copy time are
  // shown from the item's metadata.
  @MainActor
  func generateTitle() -> String {
    guard !hasImageContent else {
      return imageTitle
    }

    // 1k characters is trade-off for performance
    var title = previewableText
      .shortened(to: 1_000)
      .removingScalarsUnsafeForTitleLayout()

    if Defaults[.showSpecialSymbols] {
      if let range = title.range(of: "^ +", options: .regularExpression) {
        title = title.replacingOccurrences(of: " ", with: "·", range: range)
      }
      if let range = title.range(of: " +$", options: .regularExpression) {
        title = title.replacingOccurrences(of: " ", with: "·", range: range)
      }
      title = title
        .replacingOccurrences(of: "\n", with: "⏎")
        .replacingOccurrences(of: "\t", with: "⇥")
    } else {
      title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    return title
  }

  // The original file name of the image when it was copied with it, e.g. as a file; else
  // "Screenshot <date> at <time>" for screenshots taken by macOS, from the time they were taken
  // or copied; else "Image". Never empty. Only the image's properties are read, from its
  // memory-mapped file when it is stored in one; the image is never decoded.
  var imageTitle: String {
    if let name = originalFileName {
      return name
    }
    if let screenshot = imageContent?.value.flatMap(ImageDownsampler.screenshotProperties) {
      return Self.screenshotTitle(takenAt: screenshot.takenAt ?? firstCopiedAt)
    }
    return Self.imageTitle
  }

  // Name of the file copied, or of the image file at the web address copied with the image.
  // Nil when several files were copied, as no single name fits them.
  var originalFileName: String? {
    let urls = fileURLs
    var name: String?
    if urls.count == 1 {
      name = urls[0].lastPathComponent
    } else if urls.isEmpty, let promised = contentData([Self.promisedFileNameType]) {
      name = String(data: promised, encoding: .utf8)
    } else if urls.isEmpty, let url = webURL, Self.imageFileExtensions.contains(url.pathExtension.lowercased()) {
      name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
    }
    let title = name?
      .removingScalarsUnsafeForTitleLayout()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let title, !title.isEmpty, title != "/" else { return nil }

    return title.shortened(to: 255)
  }

  private var webURL: URL? {
    guard let data = contentData([.URL]) else { return nil }

    let url = URL(dataRepresentation: data, relativeTo: nil, isAbsolute: true)
      ?? String(data: data, encoding: .utf8).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    guard let url, ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }

    return url
  }

  var previewableText: String {
    if !fileURLs.isEmpty {
      fileURLs
        .compactMap { $0.absoluteString.removingPercentEncoding }
        .joined(separator: "\n")
    } else if let text = text, !text.isEmpty {
      text
    } else if let rtf = rtf, !rtf.string.isEmpty {
      rtf.string
    } else if let html = html, !html.string.isEmpty {
      html.string
    } else {
      title
    }
  }

  var fileURLs: [URL] {
    guard !universalClipboardText else {
      return []
    }

    return allContentData([.fileURL])
      .compactMap { URL(dataRepresentation: $0, relativeTo: nil, isAbsolute: true) }
  }

  var htmlData: Data? { contentData([.html]) }
  var html: NSAttributedString? {
    guard let data = htmlData else {
      return nil
    }

    return NSAttributedString(html: data, documentAttributes: nil)
  }

  var imageData: Data? {
    var data: Data?
    data = contentData(Self.imageTypes)
    if data == nil, universalClipboardImage, let url = fileURLs.first {
      data = try? Data(contentsOf: url)
    }

    return data
  }

  // Decodes the full-size image on every call. Views use the reduced copies of
  // `HistoryItemDecorator` instead.
  var image: NSImage? {
    imageData.flatMap(NSImage.init(data:))
  }

  var rtfData: Data? { contentData([.rtf]) }
  var rtf: NSAttributedString? {
    guard let data = rtfData else {
      return nil
    }

    return NSAttributedString(rtf: data, documentAttributes: nil)
  }

  var text: String? {
    guard let data = contentData([.string]) else {
      return nil
    }

    return String(data: data, encoding: .utf8)
  }

  var modified: Int? {
    guard let data = contentData([.modified]),
          let modified = String(data: data, encoding: .utf8) else {
      return nil
    }

    return Int(modified)
  }

  // Checks content types only, so unlike `image` it never decodes the image. Stored items
  // answer from `contentFingerprint`, so that their contents, which include the image data,
  // aren't loaded for displaying a row.
  var hasImageContent: Bool {
    if let types = fingerprintTypes {
      if !types.isDisjoint(with: Self.imageTypes.map(\.rawValue)) {
        return true
      }
      guard types.contains(NSPasteboard.PasteboardType.universalClipboard.rawValue) else {
        return false
      }
    }

    return contents.contains { Self.imageTypes.contains(NSPasteboard.PasteboardType($0.type)) } || universalClipboardImage
  }

  // The stored image representation, which is read from its file without loading it.
  var imageContent: HistoryItemContent? {
    contents.first { Self.imageTypes.contains(NSPasteboard.PasteboardType($0.type)) }
  }

  // Like `universalClipboard`, answered from `contentFingerprint` when possible.
  var isFromUniversalClipboard: Bool {
    if let types = fingerprintTypes {
      return types.contains(NSPasteboard.PasteboardType.universalClipboard.rawValue)
    }

    return universalClipboard
  }

  var fromApp: Bool { contentData([.fromApp]) != nil }
  var universalClipboard: Bool { contentData([.universalClipboard]) != nil }

  private var universalClipboardImage: Bool { universalClipboard && fileURLs.first?.pathExtension == "jpeg" }
  private var universalClipboardText: Bool {
    universalClipboard && contentData([.html, .tiff, .png, .jpeg, .rtf, .string, .heic]) != nil
  }

  private func contentData(_ types: [NSPasteboard.PasteboardType]) -> Data? {
    let content = contents.first(where: { content in
      return types.contains(NSPasteboard.PasteboardType(content.type))
    })

    return content?.value
  }

  private func allContentData(_ types: [NSPasteboard.PasteboardType]) -> [Data] {
    return contents
      .filter { types.contains(NSPasteboard.PasteboardType($0.type)) }
      .compactMap { $0.value }
  }

  // MARK: Duplicate lookup

  // Token that every item superseding this one contains in its `contentFingerprint`.
  // Nil when the item has no non-transient contents, as any item supersedes it then.
  var duplicateLookupToken: String? {
    duplicateLookupKey.map(ContentFingerprint.token)
  }

  // Key that every item superseding this one contains, see `Storage.items(containingKey:)`.
  var duplicateLookupKey: String? {
    fingerprintKeys.min()
  }

  func refreshContentFingerprint() {
    contentFingerprint = ContentFingerprint.make(keys: fingerprintKeys)
  }

  // Keys of `contentFingerprint`, computed for items stored before it existed.
  var storedFingerprintKeys: [String] {
    guard !contentFingerprint.isEmpty else { return fingerprintKeys }

    return ContentFingerprint.keys(contentFingerprint)
  }

  // Types of the non-transient contents, or nil when the fingerprint isn't computed yet.
  private var fingerprintTypes: Set<String>? {
    guard !contentFingerprint.isEmpty else { return nil }

    return ContentFingerprint.types(contentFingerprint)
  }

  private var fingerprintKeys: [String] {
    contents
      .filter { !Self.transientTypes.contains($0.type) }
      .map(\.fingerprintKey)
  }
}

// Describes the non-transient contents of an item as "|type=digest|type=digest|", so that
// items containing given contents can be found with a `contains` query on the database.
nonisolated enum ContentFingerprint {
  static func key(type: String, value: Data?) -> String {
    key(type: type, digest: digest(value))
  }

  static func key(type: String, digest: String) -> String {
    "\(type.replacingOccurrences(of: "|", with: "%7C"))=\(digest)"
  }

  static func digest(_ value: Data?) -> String {
    value.map { data in
      SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    } ?? "nil"
  }

  // Keys in a fingerprint made by `make(keys:)`.
  static func keys(_ fingerprint: String) -> [String] {
    fingerprint.split(separator: "|").map(String.init)
  }

  static func make(keys: [String]) -> String {
    let keys = Set(keys).sorted()
    guard !keys.isEmpty else { return "" }

    return "|\(keys.joined(separator: "|"))|"
  }

  static func token(_ key: String) -> String {
    "|\(key)|"
  }

  // Content types in a fingerprint made by `make(keys:)`.
  static func types(_ fingerprint: String) -> Set<String> {
    Set(fingerprint.split(separator: "|").compactMap { key in
      key.lastIndex(of: "=").map { key[..<$0].replacingOccurrences(of: "%7C", with: "|") }
    })
  }
}
