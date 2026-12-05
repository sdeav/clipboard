import AppKit
import Foundation
import Logging

// Moves the history and snippets of the SwiftData store used before ("Storage.sqlite") into
// the storage. The store is read with SQLite directly, so that SwiftData isn't loaded, one item
// at a time, so that only one payload is in memory:
//
// - Payloads too large for the database are written to files first, then the items of a batch
//   are inserted in one transaction together with the position reached in the legacy store.
//   An interrupted migration resumes from that position on the next launch; files written for
//   a batch that wasn't committed are removed as orphans.
// - The legacy store is never modified. Once every item is migrated, which is verified by
//   counting, it is kept as "Storage.legacy.sqlite" for `backupRetention`, then removed.
@MainActor
struct LegacyStoreMigrator {
  static let legacyName = "Storage.sqlite"
  static let backupName = "Storage.legacy.sqlite"
  static let backupRetention: TimeInterval = 7 * 24 * 60 * 60

  static let progressKey = "legacy_migration_last_item"
  static let migratedCountKey = "legacy_migration_item_count"
  static let snippetsKey = "legacy_migration_snippets"
  static let completedKey = "legacy_migration_completed_at"

  private static let batchItemCount = 50
  private static let batchByteCount = 64 * 1_048_576

  let storage: Storage
  private let logger = Logger(label: "com.sdeav.Clipboard.Migration")

  var legacyURL: URL { storage.directory.appending(path: Self.legacyName, directoryHint: .notDirectory) }
  var backupURL: URL { storage.directory.appending(path: Self.backupName, directoryHint: .notDirectory) }

  func migrateIfNeeded() {
    removeExpiredBackup()
    guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }

    do {
      try migrate()
    } catch {
      // The legacy store stays in place and the migration resumes on the next launch.
      logger.error("Migration of the legacy store failed: \(error)")
    }
  }

  // Returns the number of items migrated by this call.
  // At most `batchLimit` batches are migrated, as if the app quit then (used by tests).
  @discardableResult
  func migrate(batchLimit: Int = .max) throws -> Int {
    let (migrated, expected, isComplete) = try migrateItems(batchLimit: batchLimit)
    // The legacy connection is closed by now, so that the store can be moved.
    if isComplete {
      try finish(expectedCount: expected)
    }
    return migrated
  }

  // Returns the number of items migrated by this call and the number of items in the store.
  private func migrateItems(batchLimit: Int) throws -> (migrated: Int, expected: Int, isComplete: Bool) {
    let legacy = try SQLiteDatabase(url: legacyURL)
    guard try tableExists("ZHISTORYITEM", in: legacy) else {
      return (0, 0, true)
    }

    try migrateSnippets(from: legacy)
    var migrated = 0
    var batches = 0
    while true {
      guard batches < batchLimit else {
        return (migrated, 0, false)
      }
      let count = try migrateBatch(from: legacy)
      guard count > 0 else { break }
      migrated += count
      batches += 1
    }

    // Moves the changes in the log into the store, so that the backup is a single file.
    try? legacy.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    return (migrated, Int(try legacy.scalar("SELECT count(*) FROM ZHISTORYITEM") ?? 0), true)
  }

  private func migrateSnippets(from legacy: SQLiteDatabase) throws {
    guard storage.metaValue(Self.snippetsKey) == nil else { return }

    let snippets = try tableExists("ZSNIPPET", in: legacy) ? try legacy.query(
      "SELECT ZNAME, ZCONTENT, ZISCODE, ZCREATEDAT, ZUPDATEDAT, ZLASTUSEDAT FROM ZSNIPPET ORDER BY Z_PK"
    ) { row in
      [
        SQLiteValue.text(row.string(0)), .text(row.string(1)), .integer(row.int64(2)),
        .real(row.isNull(3) ? Date.now.timeIntervalSinceReferenceDate : row.double(3)),
        .real(row.isNull(4) ? Date.now.timeIntervalSinceReferenceDate : row.double(4)),
        row.isNull(5) ? .null : .real(row.double(5))
      ]
    } : []

    try storage.database.transaction {
      for values in snippets {
        try storage.database.run(
          "INSERT INTO snippets (name, content, is_code, created_at, updated_at, last_used_at) VALUES (?, ?, ?, ?, ?, ?)",
          values
        )
      }
      try storage.setMetaValue("done", for: Self.snippetsKey)
    }
  }

  private struct Content {
    var type: String
    var inlineValue: Data?
    var file: String?
    var byteCount: Int
    var digest: String
  }

  private struct Item {
    var legacyID: Int64
    var values: [SQLiteValue]
    var contents: [Content] = []
    var imageMetadata: ImageDownsampler.Metadata?
    var imageByteCount: Int?
  }

  // Migrates the next batch of items. Returns the number of migrated items.
  private func migrateBatch(from legacy: SQLiteDatabase) throws -> Int {
    let lastID = Int64(storage.metaValue(Self.progressKey) ?? "") ?? 0
    var items = try legacy.query(
      """
      SELECT Z_PK, ZAPPLICATION, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZNUMBEROFCOPIES, ZPIN, ZTITLE
      FROM ZHISTORYITEM WHERE Z_PK > ? ORDER BY Z_PK LIMIT ?
      """,
      .integer(lastID), .integer(Int64(Self.batchItemCount))
    ) { row in
      let now = Date.now.timeIntervalSinceReferenceDate
      let lastCopiedAt = row.isNull(3) ? now : row.double(3)
      return Item(legacyID: row.int64(0), values: [
        .optional(row.optionalString(1)),
        .real(row.isNull(2) ? lastCopiedAt : row.double(2)),
        .real(lastCopiedAt),
        .integer(max(row.int64(4), 1)),
        .optional(row.optionalString(5).flatMap { $0.isEmpty ? nil : $0 }),
        .text(row.optionalString(6) ?? "")
      ])
    }
    guard !items.isEmpty else { return 0 }

    var written: [String] = []
    do {
      var batchBytes = 0
      var count = 0
      for index in items.indices {
        try autoreleasepool {
          try readContents(of: &items[index], from: legacy, written: &written)
        }
        batchBytes += items[index].contents.reduce(0) { $0 + $1.byteCount }
        count += 1
        if batchBytes >= Self.batchByteCount {
          break
        }
      }
      items = Array(items.prefix(count))

      let total = Int(storage.metaValue(Self.migratedCountKey) ?? "") ?? 0
      try storage.database.transaction {
        for item in items {
          try insert(item)
        }
        try storage.setMetaValue(String(items[items.count - 1].legacyID), for: Self.progressKey)
        try storage.setMetaValue(String(total + items.count), for: Self.migratedCountKey)
      }
    } catch {
      written.forEach { storage.files.delete($0) }
      throw error
    }

    return items.count
  }

  private func readContents(of item: inout Item, from legacy: SQLiteDatabase, written: inout [String]) throws {
    let files = storage.files
    let imageTypes = Set(StorageType.images.types.map(\.rawValue))
    var contents: [Content] = []
    var metadata: ImageDownsampler.Metadata?
    var imageByteCount: Int?
    try legacy.forEach(
      "SELECT ZTYPE, ZVALUE FROM ZHISTORYITEMCONTENT WHERE ZITEM = ? ORDER BY Z_PK",
      [.integer(item.legacyID)]
    ) { row in
      let type = row.optionalString(0) ?? ""
      guard !row.isNull(1) else {
        contents.append(Content(type: type, byteCount: 0, digest: ContentFingerprint.digest(nil)))
        return
      }

      try row.withUnsafeBlob(1) { bytes in
        // The blob is used in place rather than copied, as it may be a large image.
        let data = bytes.baseAddress.map {
          Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: $0), count: bytes.count, deallocator: .none)
        } ?? Data()
        var content = Content(type: type, byteCount: data.count, digest: ContentFingerprint.digest(data))
        if PayloadStore.shouldStoreInFile(type: type, byteCount: data.count) {
          let name = try files.write(data, type: type)
          written.append(name)
          content.file = name
        } else {
          content.inlineValue = Data(data)
        }
        if metadata == nil, imageTypes.contains(type) {
          metadata = ImageDownsampler.metadata(of: data)
          imageByteCount = data.count
        }
        contents.append(content)
      }
    }

    item.contents = contents
    item.imageMetadata = metadata
    item.imageByteCount = imageByteCount
  }

  private func insert(_ item: Item) throws {
    let database = storage.database
    let keys = item.contents
      .filter { !HistoryItem.transientTypes.contains($0.type) }
      .map { ContentFingerprint.key(type: $0.type, digest: $0.digest) }
    let metadata = item.imageMetadata
    try database.run(
      """
      INSERT INTO items (application, first_copied_at, last_copied_at, number_of_copies, pin, title, fingerprint,
        pixel_width, pixel_height, point_width, point_height, image_index, image_byte_count)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      item.values + [
        .text(ContentFingerprint.make(keys: keys)),
        .optional(metadata.map { Double($0.pixelSize.width) }),
        .optional(metadata.map { Double($0.pixelSize.height) }),
        .optional(metadata.map { Double($0.pointSize.width) }),
        .optional(metadata.map { Double($0.pointSize.height) }),
        .optional(metadata.map { Int64($0.index) }),
        .optional(item.imageByteCount.map(Int64.init))
      ]
    )
    let id = database.lastInsertRowID
    for (position, content) in item.contents.enumerated() {
      try database.run(
        "INSERT INTO contents (item_id, position, type, value, file, byte_count, digest) VALUES (?, ?, ?, ?, ?, ?, ?)",
        .integer(id), .integer(Int64(position)), .text(content.type),
        content.inlineValue.map { .blob($0) } ?? .null, .optional(content.file),
        .integer(Int64(content.byteCount)), .text(content.digest)
      )
    }
    for key in Set(keys) {
      try database.run("INSERT OR IGNORE INTO content_keys (key, item_id) VALUES (?, ?)", .text(key), .integer(id))
    }
  }

  // Retires the legacy store once all of its items are migrated.
  private func finish(expectedCount: Int) throws {
    let migrated = Int(storage.metaValue(Self.migratedCountKey) ?? "") ?? 0
    guard migrated >= expectedCount else {
      logger.error("Migrated \(migrated) of \(expectedCount) items; keeping the legacy store")
      return
    }

    let fileManager = FileManager.default
    try? fileManager.removeItem(at: backupURL)
    try fileManager.moveItem(at: legacyURL, to: backupURL)
    for suffix in ["-wal", "-shm"] {
      try? fileManager.removeItem(at: URL(filePath: legacyURL.path + suffix))
    }
    try storage.database.transaction {
      try storage.setMetaValue(String(Date.now.timeIntervalSince1970), for: Self.completedKey)
      try storage.setMetaValue(nil, for: Self.progressKey)
    }
    logger.info("Migrated \(migrated) items from the legacy store")
  }

  private func removeExpiredBackup(now: Date = .now) {
    guard FileManager.default.fileExists(atPath: backupURL.path),
          let completed = storage.metaValue(Self.completedKey).flatMap(Double.init),
          now.timeIntervalSince1970 - completed > Self.backupRetention else {
      return
    }

    try? FileManager.default.removeItem(at: backupURL)
    let support = storage.directory.appending(path: ".Storage_SUPPORT", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: support)
  }

  private func tableExists(_ name: String, in database: SQLiteDatabase) throws -> Bool {
    try database.scalar("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?", .text(name)) ?? 0 > 0
  }
}
