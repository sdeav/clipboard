import AppKit
import Defaults
import Foundation
import Testing
@testable import Clipboard

extension SharedStateTests {
  @MainActor
  final class HistoryStorageTests { // swiftlint:disable:this type_body_length
    let savedLimit = Defaults[.historyLimit]
    let savedExpiration = Defaults[.historyExpiration]
    let savedSortBy = Defaults[.sortBy]
    let savedPinTo = Defaults[.pinTo]
    let savedPinOrder = Defaults[.pinOrder]
    let savedSearchMode = Defaults[.searchMode]
    let history = History.shared
    let savedPageSize = History.shared.pageSize

    init() {
      History.shared.clearAll()
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.sortBy] = .lastCopiedAt
      Defaults[.pinTo] = .top
      Defaults[.pinOrder] = PinOrder()
      Defaults[.searchMode] = .exact
      History.shared.pageSize = 5
    }

    deinit {
      let savedPageSize = savedPageSize
      SharedStateTests.onMainActor {
        History.shared.searchQuery = ""
        History.shared.pageSize = savedPageSize
      }
      Defaults[.historyLimit] = savedLimit
      Defaults[.historyExpiration] = savedExpiration
      Defaults[.sortBy] = savedSortBy
      Defaults[.pinTo] = savedPinTo
      Defaults[.pinOrder] = savedPinOrder
      Defaults[.searchMode] = savedSearchMode
    }

    // MARK: Paging

    @Test("Loads unpinned items page by page")
    func loadsPages() async throws {
      let added = (0..<12).map { history.add(historyItem("item \($0)")) }
      try await history.load()

      #expect(history.unpinnedItems.map(\.title) == titles(of: added.reversed().prefix(5)))
      #expect(history.hasMoreUnpinnedItems)

      // Rows far from the end don't load anything.
      history.loadMoreIfNeeded(after: history.unpinnedItems[0])
      #expect(history.unpinnedItems.count == 5)

      history.loadMoreIfNeeded(after: try #require(history.unpinnedItems.last))
      #expect(history.unpinnedItems.count == 10)
      history.loadMoreIfNeeded(after: try #require(history.unpinnedItems.last))
      #expect(history.unpinnedItems.map(\.title) == titles(of: added.reversed()))
      #expect(!history.hasMoreUnpinnedItems)
    }

    @Test("Pages follow the sort order", arguments: Sorter.By.allCases)
    func pagesFollowSortOrder(sortBy: Sorter.By) async throws {
      Defaults[.sortBy] = sortBy
      for index in 0..<12 {
        let item = history.add(historyItem("item \(index)")).item
        item.numberOfCopies = (index * 7) % 5 + 1
        item.firstCopiedAt = Date(timeIntervalSinceNow: TimeInterval(-((index * 3) % 12) * 60))
      }
      Storage.shared.saveIfNeeded()
      try await history.load()
      history.ensureLoaded(count: 12)

      let items = history.unpinnedItems.map(\.item)
      #expect(items.count == 12)
      #expect(items.map(\.rowID) == Sorter().sort(items, by: sortBy).map(\.rowID))
    }

    @Test("Inserting copies keeps the loaded items sorted within the idle limit")
    func insertKeepsLoadedItemsSorted() async throws {
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }
      try await history.load()

      for index in 0..<history.idleItemLimit {
        history.add(historyItem("new \(index)"))
      }
      #expect(history.unpinnedItems.map(\.title) == (0..<history.idleItemLimit).reversed().map { "new \($0)" })

      let total = 12 + history.idleItemLimit
      history.ensureLoaded(count: total)
      #expect(history.unpinnedItems.count == total)
      #expect(Set(history.unpinnedItems.map(\.title)).count == total)
    }

    @Test("Closing keeps idle rows and reopening loads the first page")
    func unloadsExtraPages() async throws {
      history.pageSize = history.idleItemLimit + 5
      let total = history.pageSize + 12
      for index in 0..<total {
        history.add(historyItem("item \(index)"))
      }
      try await history.load()
      history.ensureLoaded(count: total)

      history.popupDidClose()
      let titles = (0..<total).reversed().map { "item \($0)" }
      #expect(history.unpinnedItems.map(\.title) == Array(titles.prefix(history.idleItemLimit)))
      #expect(history.hasMoreUnpinnedItems)

      history.popupWillOpen()
      #expect(history.unpinnedItems.prefix(history.pageSize).map(\.title) == Array(titles.prefix(history.pageSize)))

      history.ensureLoaded(count: total)
      #expect(history.unpinnedItems.map(\.title) == titles)
    }

    // MARK: Search

    @Test("Search covers items that are not loaded")
    func searchCoversUnloadedItems() async throws {
      history.add(historyItem("old needle"))
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }
      try await history.load()
      #expect(!history.unpinnedItems.contains { $0.title == "old needle" })

      history.searchQuery = "NEEDLE"
      await history.applySearchQuery()

      #expect(history.unpinnedItems.map(\.title) == ["old needle"])
      #expect(history.unpinnedItems.first?.attributedTitle != nil)

      history.popupDidClose()
      #expect(history.searchQuery == "NEEDLE")
      #expect(history.unpinnedItems.isEmpty)
      #expect(history.unpinnedSearchResultCount == 0)
      history.popupWillOpen()
      let deadline = ContinuousClock.now + .seconds(2)
      while history.unpinnedItems.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(history.unpinnedItems.map(\.title) == ["old needle"])

      history.searchQuery = ""
      await history.applySearchQuery()
      #expect(history.unpinnedItems.count == 5)
      #expect(history.unpinnedItems.allSatisfy { $0.attributedTitle == nil })
    }

    @Test("Search modes match the whole history")
    func searchModes() async throws {
      for title in ["alpha one", "beta two", "Gamma three", "delta 42", "epsilon"] {
        history.add(historyItem(title))
      }
      for index in 0..<10 {
        history.add(historyItem("filler \(index)"))
      }
      try await history.load()

      #expect(await search("gamma", mode: .exact) == ["Gamma three"])
      #expect(await search("^[a-d][a-z]+ [0-9]+$", mode: .regexp) == ["delta 42"])
      #expect(await search("[unclosed", mode: .regexp) == [])
      #expect(await search("epsln", mode: .fuzzy).first == "epsilon")
      // Mixed falls back from exact to regular expression to fuzzy.
      #expect(await search("one", mode: .mixed) == ["alpha one"])
      #expect(await search("^beta", mode: .mixed) == ["beta two"])
      #expect(await search("epsln", mode: .mixed).first == "epsilon")
    }

    @Test("Search results keep the history order and load in pages")
    func searchResultsPaging() async throws {
      Defaults[.sortBy] = .numberOfCopies
      for index in 0..<12 {
        history.add(historyItem("match \(index)")).item.numberOfCopies = index % 3 + 1
      }
      history.add(historyItem("other"))
      Storage.shared.saveIfNeeded()
      try await history.load()

      history.searchQuery = "match"
      await history.applySearchQuery()
      #expect(history.unpinnedItems.count == 5)

      history.ensureLoaded(count: 12)
      let items = history.unpinnedItems.map(\.item)
      #expect(items.count == 12)
      #expect(items.map(\.rowID) == Sorter().sort(items, by: .numberOfCopies).map(\.rowID))
      // Shortcuts still go to the first 9 results.
      #expect(history.unpinnedItems.prefix(9).allSatisfy { !$0.shortcuts.isEmpty })
    }

    @Test("Search includes pinned items")
    func searchIncludesPinnedItems() async throws {
      let pinned = history.add(historyItem("pinned match"))
      history.togglePin(pinned)
      history.add(historyItem("unpinned match"))

      history.searchQuery = "match"
      await history.applySearchQuery()

      #expect(history.pinnedItems == [pinned])
      #expect(history.unpinnedItems.map(\.title) == ["unpinned match"])
    }

    @Test("Deleting a search result")
    func deletingSearchResult() async throws {
      for index in 0..<3 {
        history.add(historyItem("match \(index)"))
      }
      history.searchQuery = "match"
      await history.applySearchQuery()

      let deleted = try #require(history.unpinnedItems.first)
      history.delete(deleted)
      #expect(history.unpinnedItems.map(\.title) == ["match 1", "match 0"])
      try assertStorageCounts(items: 2)
    }

    // MARK: Duplicates

    @Test("Duplicates are found beyond the loaded items")
    func duplicatesBeyondLoadedItems() async throws {
      history.add(historyItem("duplicate"))
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }
      try await history.load()
      #expect(!history.unpinnedItems.contains { $0.title == "duplicate" })

      let merged = history.add(historyItem("duplicate"))

      #expect(history.unpinnedItems.first == merged)
      #expect(merged.item.numberOfCopies == 2)
      try assertStorageCounts(items: 13)
    }

    @Test("Duplicates of a pinned item keep the pin")
    func duplicateOfPinnedItem() async throws {
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)
      let pin = pinned.item.pin
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }

      let merged = history.add(historyItem("pinned"))

      #expect(merged.item.pin == pin)
      #expect(history.pinnedItems == [merged])
      try assertStorageCounts(items: 13)
    }

    @Test("Superseding contents are found in the database")
    func supersedingContents() async throws {
      let rich = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("rich".utf8)),
        HistoryItemContent(type: NSPasteboard.PasteboardType.rtf.rawValue, value: Data("{\\rtf1 rich}".utf8))
      ])
      rich.title = rich.generateTitle()
      history.add(rich)
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }

      let plain = history.add(historyItem("rich"))

      #expect(plain.item.contents.count == 2)
      try assertStorageCounts(items: 13, contents: 14)
    }

    @Test("Fingerprints are backfilled for stored items")
    func backfillsFingerprints() throws {
      let items = (0..<3).map { history.add(historyItem("item \($0)")).item }
      let expected = items.map(\.contentFingerprint)
      items.forEach { $0.contentFingerprint = "" }
      Storage.shared.saveIfNeeded()

      #expect(try Storage.shared.backfillContentFingerprints() == 3)
      #expect(items.map(\.contentFingerprint) == expected)
      #expect(try Storage.shared.backfillContentFingerprints() == 0)
    }

    @Test("Fingerprint lists the non-transient contents")
    func fingerprint() {
      let item = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("a".utf8)),
        HistoryItemContent(type: NSPasteboard.PasteboardType.fromApp.rawValue, value: Data()),
        HistoryItemContent(type: "weird|type", value: nil)
      ])
      item.refreshContentFingerprint()

      let keys = item.contentFingerprint.split(separator: "|").map(String.init)
      #expect(keys.count == 2)
      #expect(keys.contains("weird%7Ctype=nil"))
      #expect(keys.contains { $0.hasPrefix("public.utf8-plain-text=") && $0.count == 23 + 32 })
      #expect(item.duplicateLookupToken.map(item.contentFingerprint.contains) == true)
    }

    // MARK: Retention

    @Test("History limit removes the oldest unpinned items only")
    func historyLimit() async throws {
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)
      Defaults[.historyLimit] = 5
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }

      #expect(history.pinnedItems == [pinned])
      try await history.load()
      history.ensureLoaded(count: 20)
      #expect(history.unpinnedItems.map(\.title) == (7..<12).reversed().map { "item \($0)" })
      try assertStorageCounts(items: 6)
    }

    @Test("Lowering the limit applies to the stored history")
    func loweringLimit() async throws {
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }
      try await history.load()
      history.ensureLoaded(count: 12)

      Defaults[.historyLimit] = 3
      history.applyRetention()

      #expect(history.unpinnedItems.map(\.title) == ["item 11", "item 10", "item 9"])
      try assertStorageCounts(items: 3)
    }

    @Test("A new copy is kept even when it sorts last")
    func newCopyIsProtected() throws {
      Defaults[.sortBy] = .numberOfCopies
      for copies in [5, 4, 3] {
        history.add(historyItem("\(copies) copies")).item.numberOfCopies = copies
      }
      Storage.shared.saveIfNeeded()
      Defaults[.historyLimit] = 3

      let new = history.add(historyItem("new"))

      #expect(history.unpinnedItems.map(\.title) == ["5 copies", "4 copies", "new"])
      #expect(new.item.numberOfCopies == 1)
      try assertStorageCounts(items: 3)
    }

    @Test("Expiration removes old unpinned items only", arguments: HistoryExpiration.allCases)
    func expiration(expiration: HistoryExpiration) async throws {
      let days = [1, 8, 31, 91, 366, 1_000]
      for day in days {
        let item = history.add(historyItem("\(day) days")).item
        item.lastCopiedAt = Date(timeIntervalSinceNow: -Double(day) * 86_400)
      }
      let pinned = history.add(historyItem("old pinned"))
      history.togglePin(pinned)
      pinned.item.lastCopiedAt = .distantPast
      Storage.shared.saveIfNeeded()
      try await history.load()

      Defaults[.historyExpiration] = expiration
      history.applyRetention()
      history.ensureLoaded(count: 10)

      let kept = expiration == .never ? days : days.filter { $0 < expiration.rawValue }
      #expect(history.unpinnedItems.map(\.title) == kept.map { "\($0) days" })
      #expect(history.pinnedItems.map(\.title) == ["old pinned"])
      try assertStorageCounts(items: kept.count + 1)
    }

    @Test("Expiration and limit combine")
    func expirationAndLimit() async throws {
      for index in 0..<10 {
        let item = history.add(historyItem("item \(index)")).item
        item.lastCopiedAt = Date(timeIntervalSinceNow: -Double(10 - index) * 86_400)
      }
      Storage.shared.saveIfNeeded()
      Defaults[.historyExpiration] = .week
      Defaults[.historyLimit] = 4

      let ids = try Storage.shared.unpinnedItemsExceedingRetention(
        limit: 4, cutoff: HistoryExpiration.week.cutoff(), sortBy: .lastCopiedAt
      )
      // 3 expired, then 3 of the remaining 7 exceed the limit.
      #expect(ids.count == 6)

      history.applyRetention()
      try await history.load()
      #expect(history.unpinnedItems.map(\.title) == ["item 9", "item 8", "item 7", "item 6"])
    }

    @Test("Retention removes loaded search results")
    func retentionWhileSearching() async throws {
      for index in 0..<6 {
        history.add(historyItem("match \(index)"))
      }
      history.searchQuery = "match"
      await history.applySearchQuery()

      Defaults[.historyLimit] = 2
      history.applyRetention()

      #expect(history.unpinnedItems.map(\.title) == ["match 5", "match 4"])
    }

    // MARK: Clearing

    @Test("Clearing keeps pinned items, including unloaded history")
    func clearingKeepsPinned() async throws {
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }
      try await history.load()

      history.clear()

      #expect(history.unpinnedItems.isEmpty)
      #expect(!history.hasMoreUnpinnedItems)
      #expect(history.pinnedItems.map(\.title) == [pinned.title])
      try assertStorageCounts(items: 1)
      try await history.load()
      #expect(history.unpinnedItems.isEmpty)
      #expect(history.pinnedItems.map(\.title) == ["pinned"])
    }

    // MARK: Statistics

    @Test("Statistics count stored items")
    func statistics() {
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)
      for index in 0..<12 {
        history.add(historyItem("item \(index)"))
      }

      let statistics = Storage.shared.statistics()
      #expect(statistics.itemCount == 13)
      #expect(statistics.pinnedCount == 1)
      #expect(statistics.diskUsage > 0)
    }

    @Test("Disk usage includes SQLite sidecars and payload files")
    func diskUsage() throws {
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      let storage = Storage(directory: directory, migratingLegacyStore: false)
      defer { try? FileManager.default.removeItem(at: directory) }

      let payload = Data(repeating: 0x61, count: PayloadStore.binaryFileThreshold)
      try storage.insert(HistoryItem(contents: [HistoryItemContent(type: "public.data", value: payload)]))
      let thumbnail = Data(repeating: 0x62, count: 100)
      _ = try storage.files.write(thumbnail, type: NSPasteboard.PasteboardType.png.rawValue, in: .thumbnails)
      try Data(count: 1_000).write(to: directory.appending(path: "Other.sqlite"))

      let sqliteSizes = try ["", "-wal", "-shm"].map { suffix in
        let url = URL(filePath: storage.databaseURL.path + suffix)
        return try #require(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
      }
      #expect(sqliteSizes.allSatisfy { $0 > 0 })
      #expect(storage.statistics().diskUsage == Int64(sqliteSizes.reduce(0, +) + payload.count + thumbnail.count))
    }

    // MARK: Migration

    @Test("Stores of the previous schema are migrated without data loss")
    func migratesLegacyStore() throws {
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }

      do {
        let legacy = try SQLiteDatabase(url: directory.appending(path: LegacyStoreMigrator.legacyName))
        try legacy.execute("""
          CREATE TABLE ZHISTORYITEM (
            Z_PK INTEGER PRIMARY KEY, ZAPPLICATION TEXT, ZFIRSTCOPIEDAT REAL, ZLASTCOPIEDAT REAL,
            ZNUMBEROFCOPIES INTEGER, ZPIN TEXT, ZTITLE TEXT
          );
          CREATE TABLE ZHISTORYITEMCONTENT (Z_PK INTEGER PRIMARY KEY, ZITEM INTEGER, ZTYPE TEXT, ZVALUE BLOB);
          """)
        for index in 0..<3 {
          let id = Int64(index + 1)
          let title = "legacy \(index)"
          try legacy.run(
            "INSERT INTO ZHISTORYITEM (Z_PK, ZNUMBEROFCOPIES, ZPIN, ZTITLE) VALUES (?, ?, ?, ?)",
            .integer(id), .integer(id), .optional(index == 0 ? "b" : nil), .text(title)
          )
          try legacy.run(
            "INSERT INTO ZHISTORYITEMCONTENT (ZITEM, ZTYPE, ZVALUE) VALUES (?, ?, ?)",
            .integer(id), .text(NSPasteboard.PasteboardType.string.rawValue), .blob(Data(title.utf8))
          )
        }
      }

      let storage = Storage(directory: directory, migratingLegacyStore: false)
      #expect(try LegacyStoreMigrator(storage: storage).migrate() == 3)
      let items = storage.items(where: "1").sorted { $0.title < $1.title }
      #expect(items.map(\.title) == ["legacy 0", "legacy 1", "legacy 2"])
      #expect(items.map(\.numberOfCopies) == [1, 2, 3])
      #expect(items.map(\.pin) == ["b", nil, nil])
      let ids = items.compactMap(\.rowID)
      #expect(ids.map { storage.contents(ofItem: $0).first?.value } == (0..<3).map { Data("legacy \($0)".utf8) })
      #expect(items.allSatisfy { !$0.contentFingerprint.isEmpty })
      #expect(storage.snippets().isEmpty)
      try storage.save(Snippet(name: "new", content: "snippet"))
      #expect(storage.snippets().map(\.name) == ["new"])
    }

    // MARK: Helpers

    private func search(_ query: String, mode: Search.Mode) async -> [String] {
      Defaults[.searchMode] = mode
      history.searchQuery = query
      await history.applySearchQuery()
      history.ensureLoaded(count: 100)
      return history.unpinnedItems.map(\.title)
    }

    private func titles(of items: some Sequence<HistoryItemDecorator>) -> [String] {
      items.map(\.title)
    }

    private func assertStorageCounts(
      items: Int,
      contents: Int? = nil,
      sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
      let storage = Storage.shared
      storage.saveIfNeeded()
      #expect(storage.count() == items, sourceLocation: sourceLocation)
      #expect(
        try storage.database.scalar("SELECT count(*) FROM contents") == Int64(contents ?? items),
        sourceLocation: sourceLocation
      )
      #expect(
        try storage.database.scalar("SELECT count(*) FROM contents WHERE item_id NOT IN (SELECT id FROM items)") == 0,
        sourceLocation: sourceLocation
      )
    }

    private func historyItem(_ value: String) -> HistoryItem {
      let item = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: value.data(using: .utf8))
      ])
      item.title = item.generateTitle()

      return item
    }
  }
}
