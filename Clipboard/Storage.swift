// swiftlint:disable file_length
import AppKit.NSPasteboard
import Foundation
import Logging

// Values of a row of the items table.
nonisolated struct StoredItem: Sendable {
  var id: Int64
  var application: String?
  var firstCopiedAt: Date
  var lastCopiedAt: Date
  var numberOfCopies: Int
  var pin: String?
  var title: String
  var fingerprint: String
  var imageMetadata: ImageDownsampler.Metadata?
  var imageByteCount: Int?
  var thumbnailFileName: String?
}

// Stores the history and snippets in a SQLite database, and large payloads such as images
// in files next to it (see `PayloadStore`). Items are loaded with their metadata only; their
// contents are read when needed and cached within `contentCacheLimit`, so that memory
// doesn't grow with the history.
@MainActor
final class Storage { // swiftlint:disable:this type_body_length
  struct Statistics: Equatable {
    var itemCount = 0
    var pinnedCount = 0
    var snippetCount = 0
    // Size of the database and payload files on disk.
    var diskUsage: Int64 = 0
  }

  static var shared = Storage()

  static let databaseName = "History.sqlite"
  static let schemaVersion: Int64 = 1
  // Loaded contents of items, e.g. texts, kept for repeated access.
  static let contentCacheLimit = 5 * 1_048_576
  // Free space in the database file worth returning to the file system.
  nonisolated static let reclaimableSpaceThreshold: Int64 = 1_048_576
  // Bulk operations by identifier are chunked to keep the SQL statements small.
  private static let chunkSize = 500

  static let itemColumns = """
    id, application, first_copied_at, last_copied_at, number_of_copies, pin, title, fingerprint,
    pixel_width, pixel_height, point_width, point_height, image_index, image_byte_count, thumbnail
    """

  nonisolated static var defaultDirectory: URL {
    URL.applicationSupportDirectory.appending(path: "Clipboard", directoryHint: .isDirectory)
  }

  let directory: URL
  let databaseURL: URL
  let database: SQLiteDatabase
  let files: PayloadStore
  let logger = Logger(label: "com.sdeav.Clipboard.Storage")

  private struct WeakItem {
    weak var item: HistoryItem?
  }

  // Loaded items by row, so that a row is represented by one instance at a time, whose
  // changes every part of the app sees.
  private var liveItems: [Int64: WeakItem] = [:]
  private var liveItemsPruneThreshold = 1_000
  private var changedItems: [ObjectIdentifier: HistoryItem] = [:]
  private var isSaveScheduled = false

  private struct CachedContent {
    var type: String
    var inlineValue: Data?
    var fileName: String?
    var byteCount: Int
    var digest: String?
  }
  private var contentCache = BoundedCache<Int64, [CachedContent]>(costLimit: contentCacheLimit)

  convenience init() {
    #if DEBUG
    if AppDelegate.isTesting || History.isRunningUnitTests {
      let directory = FileManager.default.temporaryDirectory
        .appending(path: "ClipboardStorage-\(UUID())", directoryHint: .isDirectory)
      self.init(directory: directory)
      return
    }
    #endif

    self.init(directory: Self.defaultDirectory)
  }

  init(directory: URL, migratingLegacyStore: Bool = true) {
    self.directory = directory
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    databaseURL = directory.appending(path: Self.databaseName, directoryHint: .notDirectory)
    files = PayloadStore(directory: directory)

    do {
      database = try Self.openDatabase(at: databaseURL)
    } catch {
      // A database that cannot be opened is kept for inspection, and the history starts over.
      // The legacy store, if still there, is migrated again.
      Logger(label: "com.sdeav.Clipboard.Storage").error("Cannot open database: \(error)")
      let damaged = databaseURL.appendingPathExtension("damaged-\(Int(Date.now.timeIntervalSince1970))")
      try? FileManager.default.moveItem(at: databaseURL, to: damaged)
      for suffix in ["-wal", "-shm"] {
        try? FileManager.default.removeItem(at: URL(filePath: databaseURL.path + suffix))
      }
      do {
        database = try Self.openDatabase(at: databaseURL)
      } catch {
        fatalError("Cannot create database: \(error)")
      }
    }

    processPendingFileDeletions()
    if migratingLegacyStore {
      LegacyStoreMigrator(storage: self).migrateIfNeeded()
    }
  }

  private static func openDatabase(at url: URL) throws -> SQLiteDatabase {
    let database = try SQLiteDatabase(url: url)
    // Must precede the creation of the tables to take effect.
    try database.execute("PRAGMA auto_vacuum = INCREMENTAL")
    try database.execute("PRAGMA journal_mode = WAL")
    // Every commit is durable once it returns, which costs little at the rate of copies.
    try database.execute("PRAGMA synchronous = FULL")
    try database.execute("PRAGMA foreign_keys = ON")
    // At most 2 MB of cached pages, no memory-mapped I/O, and a write-ahead log that is
    // truncated after checkpoints instead of keeping the size of the largest transaction.
    try database.execute("PRAGMA cache_size = -2048")
    try database.execute("PRAGMA mmap_size = 0")
    try database.execute("PRAGMA journal_size_limit = 4194304")
    try migrateSchema(of: database)
    return database
  }

  private static func migrateSchema(of database: SQLiteDatabase) throws {
    let version = database.pragma("user_version")
    guard version < schemaVersion else { return }

    try database.transaction {
      try database.execute("""
        CREATE TABLE IF NOT EXISTS items (
          id INTEGER PRIMARY KEY,
          application TEXT,
          first_copied_at REAL NOT NULL,
          last_copied_at REAL NOT NULL,
          number_of_copies INTEGER NOT NULL DEFAULT 1,
          pin TEXT,
          title TEXT NOT NULL DEFAULT '',
          fingerprint TEXT NOT NULL DEFAULT '',
          pixel_width REAL,
          pixel_height REAL,
          point_width REAL,
          point_height REAL,
          image_index INTEGER,
          image_byte_count INTEGER,
          thumbnail TEXT
        );
        CREATE INDEX IF NOT EXISTS items_pinned ON items(pin) WHERE pin IS NOT NULL;
        CREATE INDEX IF NOT EXISTS items_by_last_copy ON items(last_copied_at DESC, id DESC) WHERE pin IS NULL;
        CREATE INDEX IF NOT EXISTS items_by_first_copy
          ON items(first_copied_at DESC, last_copied_at DESC, id DESC) WHERE pin IS NULL;
        CREATE INDEX IF NOT EXISTS items_by_copies
          ON items(number_of_copies DESC, last_copied_at DESC, id DESC) WHERE pin IS NULL;

        CREATE TABLE IF NOT EXISTS contents (
          id INTEGER PRIMARY KEY,
          item_id INTEGER NOT NULL REFERENCES items(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          type TEXT NOT NULL,
          value BLOB,
          file TEXT,
          byte_count INTEGER NOT NULL DEFAULT 0,
          digest TEXT
        );
        CREATE INDEX IF NOT EXISTS contents_by_item ON contents(item_id, position);
        CREATE INDEX IF NOT EXISTS contents_by_file ON contents(file) WHERE file IS NOT NULL;

        CREATE TABLE IF NOT EXISTS content_keys (
          key TEXT NOT NULL,
          item_id INTEGER NOT NULL REFERENCES items(id) ON DELETE CASCADE,
          PRIMARY KEY (key, item_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS content_keys_by_item ON content_keys(item_id);

        CREATE TABLE IF NOT EXISTS snippets (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL,
          content TEXT NOT NULL,
          is_code INTEGER NOT NULL DEFAULT 0,
          created_at REAL NOT NULL,
          updated_at REAL NOT NULL,
          last_used_at REAL
        );

        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value) WITHOUT ROWID;

        -- Files of removed rows, deleted once the removal is committed. See
        -- `processPendingFileDeletions()`.
        CREATE TABLE IF NOT EXISTS file_deletions (path TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TRIGGER IF NOT EXISTS contents_file_released AFTER DELETE ON contents
          WHEN old.file IS NOT NULL
          BEGIN INSERT OR IGNORE INTO file_deletions(path) VALUES ('Payloads/' || old.file); END;
        CREATE TRIGGER IF NOT EXISTS contents_file_replaced AFTER UPDATE OF file ON contents
          WHEN old.file IS NOT NULL AND old.file IS NOT new.file
          BEGIN INSERT OR IGNORE INTO file_deletions(path) VALUES ('Payloads/' || old.file); END;
        CREATE TRIGGER IF NOT EXISTS items_thumbnail_released AFTER DELETE ON items
          WHEN old.thumbnail IS NOT NULL AND old.thumbnail != ''
          BEGIN INSERT OR IGNORE INTO file_deletions(path) VALUES ('Thumbnails/' || old.thumbnail); END;
        CREATE TRIGGER IF NOT EXISTS items_thumbnail_replaced AFTER UPDATE OF thumbnail ON items
          WHEN old.thumbnail IS NOT NULL AND old.thumbnail != '' AND old.thumbnail IS NOT new.thumbnail
          BEGIN INSERT OR IGNORE INTO file_deletions(path) VALUES ('Thumbnails/' || old.thumbnail); END;
        """)
      try database.execute("PRAGMA user_version = \(schemaVersion)")
    }
  }

  // MARK: Metadata

  func metaValue(_ key: String) -> String? {
    try? database.query("SELECT value FROM meta WHERE key = ?", .text(key)) { $0.optionalString(0) }.first ?? nil
  }

  func setMetaValue(_ value: String?, for key: String) throws {
    if let value {
      try database.run("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", .text(key), .text(value))
    } else {
      try database.run("DELETE FROM meta WHERE key = ?", .text(key))
    }
  }

  // MARK: Items

  func item(_ row: SQLiteRow) -> HistoryItem {
    let id = row.int64(0)
    if let item = liveItems[id]?.item {
      return item
    }

    var metadata: ImageDownsampler.Metadata?
    if let pixelWidth = row.optionalDouble(8) {
      metadata = ImageDownsampler.Metadata(
        pixelSize: NSSize(width: pixelWidth, height: row.double(9)),
        pointSize: NSSize(width: row.double(10), height: row.double(11)),
        index: row.int(12)
      )
    }
    let item = HistoryItem(stored: StoredItem(
      id: id,
      application: row.optionalString(1),
      firstCopiedAt: row.date(2),
      lastCopiedAt: row.date(3),
      numberOfCopies: row.int(4),
      pin: row.optionalString(5),
      title: row.string(6),
      fingerprint: row.string(7),
      imageMetadata: metadata,
      imageByteCount: row.optionalInt64(13).map(Int.init),
      thumbnailFileName: row.optionalString(14)
    ), storage: self)
    register(item, id: id)
    return item
  }

  // Items matching the SQL `condition`, e.g. "pin IS NULL ORDER BY ...".
  func items(where condition: String, _ values: [SQLiteValue] = []) -> [HistoryItem] {
    saveIfNeeded()
    do {
      return try database.query("SELECT \(Self.itemColumns) FROM items WHERE \(condition)", values, map: item)
    } catch {
      logger.error("Cannot load items: \(error)")
      return []
    }
  }

  func item(id: Int64) -> HistoryItem? {
    if let item = liveItems[id]?.item {
      return item
    }

    return items(where: "id = ?", [.integer(id)]).first
  }

  // Items in the order of `ids`, without the ones no longer stored.
  func items(ids: [Int64]) -> [HistoryItem] {
    var byID: [Int64: HistoryItem] = [:]
    for start in stride(from: 0, to: ids.count, by: Self.chunkSize) {
      let chunk = ids[start..<min(start + Self.chunkSize, ids.count)]
      let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
      for item in items(where: "id IN (\(placeholders))", chunk.map { .integer($0) }) {
        if let id = item.rowID {
          byID[id] = item
        }
      }
    }
    return ids.compactMap { byID[$0] }
  }

  func pinnedItems() -> [HistoryItem] {
    items(where: "pin IS NOT NULL")
  }

  // A page of unpinned items in the order of `sortBy`.
  func unpinnedItems(offset: Int, limit: Int, sortBy: Sorter.By) -> [HistoryItem] {
    items(
      where: "pin IS NULL ORDER BY \(Sorter.orderBy(sortBy)) LIMIT ? OFFSET ?",
      [.integer(Int64(limit)), .integer(Int64(offset))]
    )
  }

  // Items containing the content with the fingerprint key, i.e. candidates for duplicates.
  func items(containingKey key: String) -> [HistoryItem] {
    items(where: "id IN (SELECT item_id FROM content_keys WHERE key = ?)", [.text(key)])
  }

  func count(where condition: String = "1", _ values: [SQLiteValue] = []) -> Int {
    saveIfNeeded()
    return Int((try? database.scalar("SELECT count(*) FROM items WHERE \(condition)", values)) ?? 0)
  }

  // Contents of the stored item, from the cache when loaded recently.
  func contents(ofItem id: Int64) -> [HistoryItemContent] {
    let cached: [CachedContent]
    if let value = contentCache.value(for: id) {
      cached = value
    } else {
      do {
        cached = try database.query(
          "SELECT type, value, file, byte_count, digest FROM contents WHERE item_id = ? ORDER BY position, id",
          .integer(id)
        ) { row in
          CachedContent(
            type: row.string(0),
            inlineValue: row.data(1),
            fileName: row.optionalString(2),
            byteCount: row.int(3),
            digest: row.optionalString(4)
          )
        }
      } catch {
        logger.error("Cannot load contents: \(error)")
        return []
      }
      let cost = cached.reduce(0) { $0 + ($1.inlineValue?.count ?? 0) + 128 }
      contentCache.insert(cached, for: id, cost: cost)
    }

    return cached.map { content in
      HistoryItemContent(
        type: content.type,
        inlineValue: content.inlineValue,
        fileURL: content.fileName.flatMap { files.url(of: $0) },
        byteCount: content.byteCount,
        digest: content.digest
      )
    }
  }

  var cachedContentByteCount: Int { contentCache.totalCost }

  // Drops the cached contents, e.g. when the popup closes.
  func releaseCaches() {
    contentCache.removeAll()
    pruneLiveItems()
    database.releaseMemory()
  }

  // Stores a new item with its contents. When `existing` is given, its contents are moved to
  // the new item instead, without writing them again, and `existing` is removed. Large
  // payloads are written to files before the database transaction that references them.
  func insert(_ item: HistoryItem, adoptingContentsOf existing: HistoryItem? = nil) throws {
    guard item.rowID == nil else {
      try save(item)
      return
    }

    let existingID = existing?.rowID
    let contents = existingID == nil ? item.contents : []
    if existingID == nil, item.imageMetadata == nil, let image = item.imageContent, let data = image.value {
      item.imageMetadata = ImageDownsampler.metadata(of: data)
      item.imageByteCount = data.count
    }
    if let existing, existingID != nil {
      item.imageMetadata = existing.imageMetadata
      item.imageByteCount = existing.imageByteCount
      item.thumbnailFileName = existing.thumbnailFileName
    }

    var writtenFiles: [String] = []
    var rows: [(content: HistoryItemContent, file: String?)] = []
    do {
      for content in contents {
        rows.append((content, try fileName(for: content, written: &writtenFiles)))
      }

      let keys = item.storedFingerprintKeys
      let id = try database.transaction {
        try database.run(
          """
          INSERT INTO items (application, first_copied_at, last_copied_at, number_of_copies, pin, title, fingerprint,
            pixel_width, pixel_height, point_width, point_height, image_index, image_byte_count, thumbnail)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
          itemValues(item)
        )
        let id = database.lastInsertRowID
        if let existingID {
          try database.run("UPDATE contents SET item_id = ? WHERE item_id = ?", .integer(id), .integer(existingID))
          // The thumbnail now belongs to the new item.
          try database.run("UPDATE items SET thumbnail = NULL WHERE id = ?", .integer(existingID))
          try database.run("DELETE FROM items WHERE id = ?", .integer(existingID))
        } else {
          try insertContentRows(rows, itemID: id)
        }
        try replaceKeys(keys, itemID: id)
        return id
      }

      item.didStore(rowID: id, storage: self)
      register(item, id: id)
      if let existing, let existingID {
        forget(existing, id: existingID)
      }
    } catch {
      writtenFiles.forEach { files.delete($0) }
      throw error
    }
  }

  // Saves the changed properties and contents of a stored item.
  func save(_ item: HistoryItem) throws {
    guard let id = item.rowID else { return }

    changedItems[ObjectIdentifier(item)] = nil
    let hasContentChanges = item.hasContentChanges
    var writtenFiles: [String] = []
    do {
      var rows: [(content: HistoryItemContent, file: String?)] = []
      if hasContentChanges {
        for content in item.contents {
          rows.append((content, try fileName(for: content, written: &writtenFiles)))
        }
      }

      let keys = item.storedFingerprintKeys
      try database.transaction {
        try database.run(
          """
          UPDATE items SET application = ?, first_copied_at = ?, last_copied_at = ?, number_of_copies = ?, pin = ?,
            title = ?, fingerprint = ?, pixel_width = ?, pixel_height = ?, point_width = ?, point_height = ?,
            image_index = ?, image_byte_count = ?, thumbnail = ?
          WHERE id = ?
          """,
          itemValues(item) + [.integer(id)]
        )
        if hasContentChanges {
          try database.run("DELETE FROM contents WHERE item_id = ?", .integer(id))
          try insertContentRows(rows, itemID: id)
        }
        try replaceKeys(keys, itemID: id)
      }
    } catch {
      writtenFiles.forEach { files.delete($0) }
      throw error
    }

    if hasContentChanges {
      contentCache.removeValue(for: id)
      item.didStore(rowID: id, storage: self)
      processPendingFileDeletions()
    }
  }

  func itemDidChange(_ item: HistoryItem) {
    changedItems[ObjectIdentifier(item)] = item
    guard !isSaveScheduled else { return }

    isSaveScheduled = true
    DispatchQueue.main.async { [weak self] in
      self?.saveIfNeeded()
    }
  }

  var hasChanges: Bool { !changedItems.isEmpty }

  func saveIfNeeded() {
    isSaveScheduled = false
    guard !changedItems.isEmpty else { return }

    let items = changedItems.values
    changedItems = [:]
    for item in items {
      do {
        try save(item)
      } catch {
        logger.error("Cannot save item: \(error)")
      }
    }
  }

  func delete(_ item: HistoryItem) throws {
    guard let id = item.rowID else { return }

    try deleteItems([id])
  }

  // Removes the items, their contents and their files.
  func deleteItems(_ ids: [Int64]) throws {
    guard !ids.isEmpty else { return }

    saveIfNeeded()
    try database.transaction {
      for start in stride(from: 0, to: ids.count, by: Self.chunkSize) {
        let chunk = ids[start..<min(start + Self.chunkSize, ids.count)]
        let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
        try database.run("DELETE FROM items WHERE id IN (\(placeholders))", chunk.map { .integer($0) })
      }
    }
    for id in ids {
      if let item = liveItems[id]?.item {
        forget(item, id: id)
      }
      contentCache.removeValue(for: id)
    }
    processPendingFileDeletions()
  }

  // Removes all unpinned items, or all items.
  func deleteAll(includingPinned: Bool) throws {
    saveIfNeeded()
    let condition = includingPinned ? "1" : "pin IS NULL"
    let ids = try database.query("SELECT id FROM items WHERE \(condition)") { $0.int64(0) }
    try database.transaction {
      try database.run("DELETE FROM items WHERE \(condition)")
    }
    for id in ids {
      if let item = liveItems[id]?.item {
        forget(item, id: id)
      }
    }
    contentCache.removeAll()
    processPendingFileDeletions()
    reclaimUnusedSpace()
  }

  // Unpinned items to remove so that the history satisfies the retention settings:
  // items last copied before `cutoff`, then the items exceeding `limit` in `sortBy` order.
  // The `protected` item (e.g. the one just copied) is never selected for the limit.
  func unpinnedItemsExceedingRetention(
    limit: Int?,
    cutoff: Date?,
    sortBy: Sorter.By,
    protecting protected: Int64? = nil
  ) throws -> [Int64] {
    saveIfNeeded()

    var ids: [Int64] = []
    if let cutoff {
      ids += try database.query(
        "SELECT id FROM items WHERE pin IS NULL AND last_copied_at < ?", .date(cutoff)
      ) { $0.int64(0) }
    }

    guard let limit else {
      return ids
    }

    let since = SQLiteValue.date(cutoff ?? .distantPast)
    let remaining = try database.scalar(
      "SELECT count(*) FROM items WHERE pin IS NULL AND last_copied_at >= ?", since
    ) ?? 0
    guard remaining > limit else {
      return ids
    }

    let exceeding = { (offset: Int) in
      try self.database.query(
        """
        SELECT id FROM items WHERE pin IS NULL AND last_copied_at >= ?
        ORDER BY \(Sorter.orderBy(sortBy)) LIMIT -1 OFFSET ?
        """,
        since, .integer(Int64(offset))
      ) { $0.int64(0) }
    }
    var exceedingIDs = try exceeding(limit)
    if let protected, exceedingIDs.contains(protected) {
      // Keep the protected item in place of the last item within the limit.
      exceedingIDs = try exceeding(max(limit - 1, 0)).filter { $0 != protected }
    }

    return ids + exceedingIDs
  }

  // Sets the reduced image of an item, e.g. once made in the background. Loaded instances
  // are updated, so their rows follow.
  func updateImage(ofItem id: Int64, thumbnailFileName: String) {
    guard let item = item(id: id) else {
      files.delete(thumbnailFileName, in: .thumbnails)
      return
    }

    item.thumbnailFileName = thumbnailFileName
    saveIfNeeded()
  }

  private func itemValues(_ item: HistoryItem) -> [SQLiteValue] {
    let metadata = item.imageMetadata
    return [
      .optional(item.application),
      .date(item.firstCopiedAt),
      .date(item.lastCopiedAt),
      .integer(Int64(item.numberOfCopies)),
      .optional(item.pin),
      .text(item.title),
      .text(item.contentFingerprint),
      .optional(metadata.map { Double($0.pixelSize.width) }),
      .optional(metadata.map { Double($0.pixelSize.height) }),
      .optional(metadata.map { Double($0.pointSize.width) }),
      .optional(metadata.map { Double($0.pointSize.height) }),
      .optional(metadata.map { Int64($0.index) }),
      .optional(item.imageByteCount.map(Int64.init)),
      .optional(item.thumbnailFileName)
    ]
  }

  // The payload file of a content: the one it was loaded from, or a new one when it is
  // too large for the database.
  private func fileName(for content: HistoryItemContent, written: inout [String]) throws -> String? {
    if let fileURL = content.fileURL,
       fileURL.deletingLastPathComponent().standardizedFileURL == files.url(of: .payloads).standardizedFileURL {
      return fileURL.lastPathComponent
    }
    guard PayloadStore.shouldStoreInFile(type: content.type, byteCount: content.byteCount),
          let value = content.value else {
      return nil
    }

    let name = try files.write(value, type: content.type)
    written.append(name)
    return name
  }

  private func insertContentRows(_ rows: [(content: HistoryItemContent, file: String?)], itemID: Int64) throws {
    for (position, row) in rows.enumerated() {
      let inline: SQLiteValue = row.file == nil ? (row.content.value.map { .blob($0) } ?? .null) : .null
      try database.run(
        "INSERT INTO contents (item_id, position, type, value, file, byte_count, digest) VALUES (?, ?, ?, ?, ?, ?, ?)",
        .integer(itemID), .integer(Int64(position)), .text(row.content.type), inline, .optional(row.file),
        .integer(Int64(row.content.byteCount)), .text(row.content.digest)
      )
    }
  }

  private func replaceKeys(_ keys: [String], itemID: Int64) throws {
    try database.run("DELETE FROM content_keys WHERE item_id = ?", .integer(itemID))
    for key in Set(keys) {
      try database.run("INSERT OR IGNORE INTO content_keys (key, item_id) VALUES (?, ?)", .text(key), .integer(itemID))
    }
  }

  private func register(_ item: HistoryItem, id: Int64) {
    liveItems[id] = WeakItem(item: item)
    if liveItems.count > liveItemsPruneThreshold {
      pruneLiveItems()
    }
  }

  private func forget(_ item: HistoryItem, id: Int64) {
    liveItems[id] = nil
    changedItems[ObjectIdentifier(item)] = nil
    item.didDelete()
  }

  private func pruneLiveItems() {
    liveItems = liveItems.filter { $0.value.item != nil }
    liveItemsPruneThreshold = max(1_000, liveItems.count * 2)
  }

  // MARK: Files

  // Deletes the files of removed rows, which the database records in the same transaction as
  // the removal, and the previews made of removed thumbnails. Running after the commit, and again on launch after a crash, this never
  // deletes a file the database still references, and never misses one it doesn't.
  func processPendingFileDeletions() {
    guard let paths = try? database.query("SELECT path FROM file_deletions", map: { $0.string(0) }),
          !paths.isEmpty else {
      return
    }

    var removedThumbnails: Set<String> = []
    for path in paths {
      let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
      guard parts.count == 2, let folder = PayloadStore.Folder(rawValue: parts[0]) else { continue }

      let isReferenced = switch folder {
      case .payloads:
        (try? database.scalar("SELECT 1 FROM contents WHERE file = ? LIMIT 1", .text(parts[1]))) != nil
      case .thumbnails:
        (try? database.scalar("SELECT 1 FROM items WHERE thumbnail = ? LIMIT 1", .text(parts[1]))) != nil
      case .previews:
        false
      }
      if !isReferenced {
        files.delete(parts[1], in: folder)
        if folder == .thumbnails {
          removedThumbnails.insert(parts[1])
        }
      }
    }
    files.deletePreviews(of: removedThumbnails)
    try? database.transaction {
      for path in paths {
        try database.run("DELETE FROM file_deletions WHERE path = ?", .text(path))
      }
    }
  }

  // Removes files no row references, e.g. written for a copy that wasn't stored as the app
  // quit. Returns the number of removed files.
  @discardableResult
  func removeOrphanedFiles(minimumAge: TimeInterval = 60) -> Int {
    saveIfNeeded()
    let payloads = (try? database.query("SELECT file FROM contents WHERE file IS NOT NULL") { $0.string(0) }) ?? []
    let thumbnails = (try? database.query(
      "SELECT thumbnail FROM items WHERE thumbnail IS NOT NULL AND thumbnail != ''"
    ) { $0.string(0) }) ?? []
    return files.removeOrphans(in: .payloads, referenced: Set(payloads), minimumAge: minimumAge)
      + files.removeOrphans(in: .thumbnails, referenced: Set(thumbnails), minimumAge: minimumAge)
      + files.removeOrphanedPreviews(thumbnails: Set(thumbnails), minimumAge: minimumAge)
  }

  // MARK: Snippets

  func snippets() -> [Snippet] {
    (try? database.query(
      "SELECT id, name, content, is_code, created_at, updated_at, last_used_at FROM snippets"
    ) { row in
      let snippet = Snippet(name: row.string(1), content: row.string(2), isCode: row.bool(3))
      snippet.rowID = row.int64(0)
      snippet.createdAt = row.date(4)
      snippet.updatedAt = row.date(5)
      snippet.lastUsedAt = row.optionalDate(6)
      return snippet
    }) ?? []
  }

  func save(_ snippet: Snippet) throws {
    let values: [SQLiteValue] = [
      .text(snippet.name), .text(snippet.content), .bool(snippet.isCode),
      .date(snippet.createdAt), .date(snippet.updatedAt), .optional(snippet.lastUsedAt)
    ]
    if let id = snippet.rowID {
      try database.run(
        "UPDATE snippets SET name = ?, content = ?, is_code = ?, created_at = ?, updated_at = ?, last_used_at = ? WHERE id = ?",
        values + [.integer(id)]
      )
    } else {
      try database.run(
        "INSERT INTO snippets (name, content, is_code, created_at, updated_at, last_used_at) VALUES (?, ?, ?, ?, ?, ?)",
        values
      )
      snippet.rowID = database.lastInsertRowID
    }
  }

  func delete(_ snippets: [Snippet]) throws {
    try database.transaction {
      for snippet in snippets {
        guard let id = snippet.rowID else { continue }
        try database.run("DELETE FROM snippets WHERE id = ?", .integer(id))
        snippet.rowID = nil
      }
    }
  }

  // MARK: Maintenance

  func statistics() -> Statistics {
    saveIfNeeded()
    let databaseSize = ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
      let url = URL(filePath: databaseURL.path + suffix)
      return total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    return Statistics(
      itemCount: count(),
      pinnedCount: count(where: "pin IS NOT NULL"),
      snippetCount: Int((try? database.scalar("SELECT count(*) FROM snippets")) ?? 0),
      diskUsage: PayloadStore.Folder.allCases.reduce(databaseSize) { $0 + files.size(of: $1) }
    )
  }

  // Space of deleted rows stays in the database file as free pages until it is released with
  // an incremental vacuum, and the write-ahead log is truncated after a checkpoint.
  // Returns the number of bytes released from the database.
  @discardableResult
  func reclaimUnusedSpace(threshold: Int64 = reclaimableSpaceThreshold) -> Int64 {
    saveIfNeeded()
    let pageSize = database.pragma("page_size")
    let freePages = database.pragma("freelist_count")
    var released: Int64 = 0
    if freePages * pageSize >= threshold, (try? database.execute("PRAGMA incremental_vacuum")) != nil {
      released = (freePages - database.pragma("freelist_count")) * pageSize
    }
    try? database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    return released
  }

  // Titles stored before the sanitization in `HistoryItem.generateTitle()` may
  // contain scalars that hang CoreText on macOS 26. Such an item makes the app
  // spin at 100% CPU on every launch without ever drawing its window, so the
  // store has to be healed before the history is first rendered.
  // See https://github.com/p0deje/Maccy/issues/1520.
  func sanitizeTitles() throws -> Int {
    saveIfNeeded()
    var unsafe: [(id: Int64, title: String)] = []
    try database.forEach("SELECT id, title FROM items") { row in
      let title = row.string(1)
      if title.containsScalarsUnsafeForTitleLayout {
        unsafe.append((row.int64(0), title.removingScalarsUnsafeForTitleLayout()))
      }
    }
    guard !unsafe.isEmpty else { return 0 }

    try database.transaction {
      for (id, title) in unsafe {
        try database.run("UPDATE items SET title = ? WHERE id = ?", .text(title), .integer(id))
        liveItems[id]?.item?.title = title
      }
    }
    return unsafe.count
  }

  // Removes contents of types that are no longer stored. Returns the number of removed contents.
  func removeContents(where isRemoved: (String) -> Bool) throws -> Int {
    saveIfNeeded()
    let types = try database.query("SELECT DISTINCT type FROM contents") { $0.string(0) }.filter(isRemoved)
    guard !types.isEmpty else { return 0 }

    let placeholders = Array(repeating: "?", count: types.count).joined(separator: ",")
    let values = types.map { SQLiteValue.text($0) }
    let itemIDs = try database.query(
      "SELECT DISTINCT item_id FROM contents WHERE type IN (\(placeholders))", values
    ) { $0.int64(0) }
    try database.run("DELETE FROM contents WHERE type IN (\(placeholders))", values)
    let count = database.changes
    itemIDs.forEach { contentCache.removeValue(for: $0) }
    for item in items(ids: itemIDs) {
      item.refreshContentFingerprint()
    }
    saveIfNeeded()
    processPendingFileDeletions()
    return count
  }

  // Computes `HistoryItem.contentFingerprint` for items stored without it.
  func backfillContentFingerprints() throws -> Int {
    let ids = try database.query("SELECT id FROM items WHERE fingerprint = ''") { $0.int64(0) }
    for start in stride(from: 0, to: ids.count, by: Self.chunkSize) {
      for item in items(ids: Array(ids[start..<min(start + Self.chunkSize, ids.count)])) {
        item.refreshContentFingerprint()
      }
      saveIfNeeded()
    }
    return ids.count
  }

  // Names image items by their file or the time they were taken (see
  // `HistoryItem.imageTitle`), replacing the text that was recognized in them before, or only
  // generic and missing titles. Only titles change; the stored images are neither changed nor
  // decoded. Returns the number of renamed items.
  func renameImageItems(onlyGeneric: Bool = false) throws -> Int {
    saveIfNeeded()
    let generic = HistoryItem.genericImageTitles.sorted().map { SQLiteValue.text($0) }
    let ids = onlyGeneric
      ? try database.query(
        "SELECT id FROM items WHERE title IN (\(Array(repeating: "?", count: generic.count).joined(separator: ",")))",
        generic
      ) { $0.int64(0) }
      : try database.query("SELECT id FROM items") { $0.int64(0) }
    var count = 0
    for start in stride(from: 0, to: ids.count, by: Self.chunkSize) {
      for item in items(ids: Array(ids[start..<min(start + Self.chunkSize, ids.count)])) where item.hasImageContent {
        let title = item.imageTitle
        if item.title != title {
          item.title = title
          count += 1
        }
      }
      saveIfNeeded()
      contentCache.removeAll()
    }
    return count
  }

  // Regenerates the titles of all non-image items, e.g. after `showSpecialSymbols` changed.
  // Items are processed in batches, yielding in between so the app stays responsive.
  func regenerateTitles(batchSize: Int = 500) async throws {
    saveIfNeeded()
    let ids = try database.query("SELECT id FROM items") { $0.int64(0) }
    for start in stride(from: 0, to: ids.count, by: batchSize) {
      for item in items(ids: Array(ids[start..<min(start + batchSize, ids.count)])) where !item.hasImageContent {
        let title = item.generateTitle()
        if item.title != title {
          item.title = title
        }
      }
      saveIfNeeded()
      contentCache.removeAll()
      await Task.yield()
    }
  }

  // Compresses uncompressed TIFF images stored before `TIFFCompressor` was used on capture.
  // Images are processed one at a time in the background, so that only one is in memory.
  // Returns the number of compressed images.
  func compressStoredTIFFImages() async throws -> Int {
    saveIfNeeded()
    let tiffType = NSPasteboard.PasteboardType.tiff.rawValue
    let rows = try database.query(
      "SELECT id, item_id, file FROM contents WHERE type = ? AND file IS NOT NULL AND byte_count >= ?",
      .text(tiffType), .integer(Int64(TIFFCompressor.minimumByteCount))
    ) { (id: $0.int64(0), itemID: $0.int64(1), file: $0.string(2)) }

    var count = 0
    let files = files
    for row in rows {
      let compressed = await Task.detached(priority: .utility) { () -> (name: String, count: Int, digest: String)? in
        autoreleasepool {
          guard let data = files.read(row.file),
                let compressed = TIFFCompressor.compressed(data),
                let name = try? files.write(compressed, type: tiffType) else {
            return nil
          }
          return (name, compressed.count, ContentFingerprint.digest(compressed))
        }
      }.value
      guard let compressed else { continue }

      try database.run(
        "UPDATE contents SET file = ?, byte_count = ?, digest = ? WHERE id = ? AND file = ?",
        .text(compressed.name), .integer(Int64(compressed.count)), .text(compressed.digest),
        .integer(row.id), .text(row.file)
      )
      guard database.changes == 1 else {
        files.delete(compressed.name)
        continue
      }

      contentCache.removeValue(for: row.itemID)
      if let item = item(id: row.itemID) {
        item.refreshContentFingerprint()
        if item.imageContent?.type == tiffType {
          item.imageByteCount = compressed.count
        }
      }
      saveIfNeeded()
      processPendingFileDeletions()
      count += 1
    }

    return count
  }
}
