import AppKit
import Foundation

// Files next to the database holding what is too large to keep in it: the original images and
// other large clipboard payloads, byte for byte as captured, reduced copies of the images for
// the list, and larger ones for the preview panel. The database only references the files by
// name; previews are named after the thumbnail of their image (see `previewName(of:pixels:)`).
nonisolated struct PayloadStore: Sendable {
  enum Folder: String, CaseIterable {
    case payloads = "Payloads"
    case thumbnails = "Thumbnails"
    case previews = "Previews"
  }

  // Contents of these sizes and larger are stored in files: any binary data from 64 KB and,
  // as text is searched and previewed from the database, text from 1 MB.
  static let binaryFileThreshold = 64 * 1_024
  static let textFileThreshold = 1_024 * 1_024
  private static let textTypes = Set(StorageType.text.types.map(\.rawValue) + [
    NSPasteboard.PasteboardType.fileURL.rawValue,
    NSPasteboard.PasteboardType.URL.rawValue
  ])

  let directory: URL

  init(directory: URL) {
    self.directory = directory
    for folder in Folder.allCases {
      try? FileManager.default.createDirectory(at: url(of: folder), withIntermediateDirectories: true)
    }
  }

  static func shouldStoreInFile(type: String, byteCount: Int) -> Bool {
    byteCount >= (textTypes.contains(type) ? textFileThreshold : binaryFileThreshold)
  }

  func url(of folder: Folder) -> URL {
    directory.appending(path: folder.rawValue, directoryHint: .isDirectory)
  }

  // Nil for names that aren't a plain file name, so that a damaged database can never
  // reference files elsewhere.
  func url(of name: String, in folder: Folder = .payloads) -> URL? {
    guard !name.isEmpty, name == (name as NSString).lastPathComponent, !name.hasPrefix(".") else {
      return nil
    }

    return url(of: folder).appending(path: name, directoryHint: .notDirectory)
  }

  // Writes the data to a new file and returns its name. The data is written to a temporary
  // file first, flushed to disk and then renamed, so that a file with its final name is always
  // complete, even after a crash or a power loss.
  func write(_ data: Data, type: String, in folder: Folder = .payloads) throws -> String {
    let name = "\(UUID().uuidString.lowercased()).\(Self.fileExtension(for: type))"
    guard let destination = url(of: name, in: folder) else { throw CocoaError(.fileWriteInvalidFileName) }

    let temporary = url(of: folder).appending(path: ".\(name).tmp", directoryHint: .notDirectory)
    do {
      try data.write(to: temporary)
      let handle = try FileHandle(forWritingTo: temporary)
      defer { try? handle.close() }
      try handle.synchronize()
      try FileManager.default.moveItem(at: temporary, to: destination)
    } catch {
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }

    return name
  }

  // Writes the data to the file of this name, replacing it, like `write(_:type:in:)` does.
  func write(_ data: Data, named name: String, in folder: Folder) throws {
    guard let destination = url(of: name, in: folder) else { throw CocoaError(.fileWriteInvalidFileName) }

    try data.write(to: destination, options: .atomic)
  }

  func read(_ name: String, in folder: Folder = .payloads) -> Data? {
    guard let url = url(of: name, in: folder) else { return nil }

    return try? Data(contentsOf: url, options: .mappedIfSafe)
  }

  func delete(_ name: String, in folder: Folder = .payloads) {
    guard let url = url(of: name, in: folder) else { return }

    try? FileManager.default.removeItem(at: url)
  }

  // Names of the files in the folder, including leftovers of interrupted writes.
  func fileNames(in folder: Folder) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: url(of: folder).path)) ?? []
  }

  func size(of folder: Folder) -> Int64 {
    let enumerator = FileManager.default.enumerator(at: url(of: folder), includingPropertiesForKeys: [.fileSizeKey])
    var total: Int64 = 0
    while let file = enumerator?.nextObject() as? URL {
      total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }
    return total
  }

  // Removes the files the database doesn't reference, e.g. ones written for a copy that
  // wasn't stored because the app quit. Only files older than `minimumAge` are removed, so
  // that a file being written for a new copy is never mistaken for an orphan.
  // Returns the number of removed files.
  @discardableResult
  func removeOrphans(in folder: Folder, referenced: Set<String>, minimumAge: TimeInterval = 60) -> Int {
    let cutoff = Date.now.addingTimeInterval(-minimumAge)
    var count = 0
    for name in fileNames(in: folder) where !referenced.contains(name) {
      let url = url(of: folder).appending(path: name, directoryHint: .notDirectory)
      let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      guard (modified ?? .distantPast) < cutoff else { continue }

      if (try? FileManager.default.removeItem(at: url)) != nil {
        count += 1
      }
    }
    return count
  }

  // MARK: Previews

  // Preview of the image whose thumbnail is `thumbnail`, `pixels` on its longest side, so
  // that the previews of an image go away with its thumbnail.
  static func previewName(of thumbnail: String, pixels: Int) -> String {
    "\((thumbnail as NSString).deletingPathExtension)-\(pixels).preview"
  }

  // Name of the thumbnail a preview was made for, without its extension.
  static func previewOwner(_ name: String) -> String? {
    guard let separator = name.lastIndex(of: "-") else { return nil }

    return String(name[..<separator])
  }

  func deletePreviews(of thumbnails: Set<String>) {
    guard !thumbnails.isEmpty else { return }

    let owners = Set(thumbnails.map { ($0 as NSString).deletingPathExtension })
    for name in fileNames(in: .previews) where Self.previewOwner(name).map(owners.contains) ?? false {
      delete(name, in: .previews)
    }
  }

  // Marks a preview as used, so that it is removed last when the previews take too much space.
  func touchPreview(_ name: String) {
    guard let url = url(of: name, in: .previews) else { return }

    try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path)
  }

  // Removes the least recently used previews until they take at most `byteLimit`, as they
  // can be made again. Returns the number of removed files.
  @discardableResult
  func trimPreviews(toByteLimit byteLimit: Int64) -> Int {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    let urls = (try? FileManager.default.contentsOfDirectory(
      at: url(of: .previews), includingPropertiesForKeys: Array(keys)
    )) ?? []
    var previews = urls.map { url in
      let values = try? url.resourceValues(forKeys: keys)
      return (url: url, size: Int64(values?.fileSize ?? 0), modified: values?.contentModificationDate ?? .distantPast)
    }
    var total = previews.reduce(0) { $0 + $1.size }
    guard total > byteLimit else { return 0 }

    previews.sort { $0.modified < $1.modified }
    var count = 0
    for preview in previews where total > byteLimit {
      if (try? FileManager.default.removeItem(at: preview.url)) != nil {
        total -= preview.size
        count += 1
      }
    }
    return count
  }

  // Removes the previews of thumbnails that are gone, older than `minimumAge` like
  // `removeOrphans(in:referenced:minimumAge:)` does. Returns the number of removed files.
  @discardableResult
  func removeOrphanedPreviews(thumbnails: Set<String>, minimumAge: TimeInterval = 60) -> Int {
    let owners = Set(thumbnails.map { ($0 as NSString).deletingPathExtension })
    let referenced = fileNames(in: .previews).filter { name in
      Self.previewOwner(name).map(owners.contains) ?? false
    }
    return removeOrphans(in: .previews, referenced: Set(referenced), minimumAge: minimumAge)
  }

  static func fileExtension(for type: String) -> String {
    switch NSPasteboard.PasteboardType(type) {
    case .png: "png"
    case .jpeg: "jpg"
    case .heic: "heic"
    case .tiff: "tiff"
    case .pdf: "pdf"
    case .rtf: "rtf"
    case .html: "html"
    case .string: "txt"
    default: "bin"
    }
  }
}
