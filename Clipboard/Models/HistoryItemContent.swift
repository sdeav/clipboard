import Foundation

// One pasteboard representation of a history item. Stored contents keep small values inline;
// large ones, such as images, stay in a file of the payload store and are read from it, memory
// mapped, whenever `value` is accessed, so that no content keeps a large payload in memory.
final class HistoryItemContent: Hashable {
  var type: String

  var value: Data? {
    get {
      if let fileURL {
        return try? Data(contentsOf: fileURL, options: .mappedIfSafe)
      }

      return inlineValue
    }
    set {
      inlineValue = newValue
      fileURL = nil
      byteCount = newValue?.count ?? 0
      cachedDigest = nil
      item?.contentsDidChange()
    }
  }

  // Size of the value without reading it.
  private(set) var byteCount: Int
  // File holding the value in the payload store, if any.
  private(set) var fileURL: URL?
  var fileName: String? { fileURL?.lastPathComponent }
  // Whether the value is `nil` rather than empty, without reading it.
  var hasValue: Bool { fileURL != nil || inlineValue != nil }

  weak var item: HistoryItem?

  private var inlineValue: Data?
  private var cachedDigest: String?

  init(type: String, value: Data? = nil) {
    self.type = type
    self.inlineValue = value
    self.byteCount = value?.count ?? 0
  }

  // A content loaded from the storage.
  init(type: String, inlineValue: Data?, fileURL: URL?, byteCount: Int, digest: String?) {
    self.type = type
    self.inlineValue = inlineValue
    self.fileURL = fileURL
    self.byteCount = byteCount
    self.cachedDigest = digest
  }

  // Digest of the value as used by `ContentFingerprint`. Stored contents know it without
  // reading their value.
  var digest: String {
    if let cachedDigest {
      return cachedDigest
    }

    let digest = ContentFingerprint.digest(value)
    cachedDigest = digest
    return digest
  }

  var fingerprintKey: String { ContentFingerprint.key(type: type, digest: digest) }

  // Memory the content takes while loaded: inline values only.
  var loadedByteCount: Int { inlineValue?.count ?? 0 }

  // Equal type and value. Stored contents compare digests rather than reading the values.
  static func == (lhs: HistoryItemContent, rhs: HistoryItemContent) -> Bool {
    lhs === rhs || (lhs.type == rhs.type && lhs.byteCount == rhs.byteCount && lhs.hasValue == rhs.hasValue
      && lhs.digest == rhs.digest)
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(type)
    hasher.combine(byteCount)
  }
}
