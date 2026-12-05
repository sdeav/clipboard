import AppKit
import Defaults
import Foundation
import Testing
@testable import Clipboard

// Measures loading, paging, searching and pruning large histories. Timings are printed
// as "PERF|<entries>|<store>|<operation>|<milliseconds>" lines, assertions check correctness.
enum HistoryPerformance {
  static let sizes = [10_000, 50_000, 100_000]
  // Every 1000th title contains this word.
  static let rareWord = "needle"

  private static let words = [
    "lorem", "ipsum", "dolor", "sit", "amet", "consectetur", "adipiscing", "elit", "sed", "do",
    "eiusmod", "tempor", "incididunt", "labore", "dolore", "magna", "aliqua", "enim", "minim", "veniam",
    "func", "let", "var", "return", "https://example.com/path", "struct", "import", "class", "self", "nil"
  ]

  static func title(_ index: Int) -> String {
    var parts = ["entry \(index)"]
    for offset in 0..<(8 + index % 12) {
      parts.append(words[(index &* 31 &+ offset &* 7) % words.count])
    }
    if index % 1_000 == 0 {
      parts.append(rareWord)
    }
    return parts.joined(separator: " ")
  }

  // Inserts `count` unpinned items, newest first by index, plus `pinned` pinned items.
  @MainActor
  static func seed(_ count: Int, pinned: Int = 5, into storage: Storage) throws {
    let now = Date.now
    let pins = Array(HistoryItem.supportedPins.sorted().prefix(pinned))
    for start in stride(from: 0, to: count + pinned, by: 5_000) {
      try storage.database.transaction {
        for index in start..<min(start + 5_000, count + pinned) {
          let text = title(index)
          let item = HistoryItem(contents: [
            HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(text.utf8))
          ])
          item.title = text
          item.lastCopiedAt = now.addingTimeInterval(-Double(index))
          item.firstCopiedAt = item.lastCopiedAt.addingTimeInterval(-Double(index % 977) * 60)
          item.numberOfCopies = index % 7 + 1
          if index >= count {
            item.pin = pins[index - count]
            item.title = "pinned \(index - count)"
          }
          item.refreshContentFingerprint()
          try storage.insert(item)
        }
      }
    }
  }

  static func measure<T>(_ body: () throws -> T) rethrows -> (T, Double) {
    let start = ContinuousClock.now
    let result = try body()
    return (result, milliseconds(ContinuousClock.now - start))
  }

  @MainActor
  static func measure<T>(_ body: @MainActor () async throws -> T) async rethrows -> (T, Double) {
    let start = ContinuousClock.now
    let result = try await body()
    return (result, milliseconds(ContinuousClock.now - start))
  }

  static func report(_ count: Int, _ store: String, _ operation: String, _ milliseconds: Double) {
    print("PERF|\(count)|\(store)|\(operation)|\(String(format: "%.1f", milliseconds))")
  }

  // Memory the process currently uses, as shown by Activity Monitor.
  static var footprint: Int64 {
    var info = task_vm_info_data_t()
    var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
      }
    }
    return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
  }

  private static func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
  }
}

extension SharedStateTests {
  // End to end through `History`, using the test host's temporary on-disk store.
  @MainActor
  final class HistoryPerformanceTests {
    let savedLimit = Defaults[.historyLimit]
    let savedExpiration = Defaults[.historyExpiration]
    let savedSortBy = Defaults[.sortBy]
    let savedPinTo = Defaults[.pinTo]
    let savedSearchMode = Defaults[.searchMode]
    let history = History.shared

    init() {
      History.shared.clearAll()
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.sortBy] = .lastCopiedAt
      Defaults[.pinTo] = .top
      Defaults[.searchMode] = .exact
    }

    deinit {
      SharedStateTests.onMainActor {
        History.shared.searchQuery = ""
        History.shared.clearAll()
      }
      Defaults[.historyLimit] = savedLimit
      Defaults[.historyExpiration] = savedExpiration
      Defaults[.sortBy] = savedSortBy
      Defaults[.pinTo] = savedPinTo
      Defaults[.searchMode] = savedSearchMode
    }

    @Test("History at scale", arguments: HistoryPerformance.sizes)
    func historyAtScale(count: Int) async throws { // swiftlint:disable:this function_body_length
      let report = { HistoryPerformance.report(count, "history", $0, $1) }
      let storage = Storage.shared

      let ((), seedTime) = try HistoryPerformance.measure { try HistoryPerformance.seed(count, into: storage) }
      report("seed", seedTime)

      let footprintBeforeLoad = HistoryPerformance.footprint
      let ((), loadTime) = try await HistoryPerformance.measure { try await history.load() }
      report("load first page", loadTime)
      report("load footprint delta MB", Double(HistoryPerformance.footprint - footprintBeforeLoad) / 1e6)
      #expect(history.pinnedItems.count == 5)
      #expect(history.unpinnedItems.count == history.pageSize)
      #expect(history.hasMoreUnpinnedItems)
      #expect(history.unpinnedItems.first?.title == HistoryPerformance.title(0))

      let (statistics, statisticsTime) = HistoryPerformance.measure { Storage.shared.statistics() }
      report("statistics", statisticsTime)
      #expect(statistics.itemCount == count + 5)
      #expect(statistics.pinnedCount == 5)

      let ((), pagingTime) = HistoryPerformance.measure {
        for _ in 0..<10 {
          history.loadMoreIfNeeded(after: history.unpinnedItems[history.unpinnedItems.count - 1])
        }
      }
      report("load 10 more pages (avg per page)", pagingTime / 10)
      let loaded = history.unpinnedItems
      #expect(loaded.count == history.pageSize * 11)
      #expect(loaded.indices.allSatisfy { loaded[$0].title == HistoryPerformance.title($0) })

      for (mode, query, expected) in [
        (Search.Mode.exact, HistoryPerformance.rareWord, count / 1_000),
        (.exact, "ENTRY 1234", count > 1_234 ? 1 + min(count, 12_350) / 12_350 * 10 + 1 : 0),
        (.exact, "lorem", nil),
        (.regexp, "entry [0-9]+000 ", nil),
        (.fuzzy, "nedle", nil),
        (.mixed, HistoryPerformance.rareWord, count / 1_000)
      ] as [(Search.Mode, String, Int?)] {
        Defaults[.searchMode] = mode
        history.searchQuery = query
        let ((), searchTime) = await HistoryPerformance.measure { await history.applySearchQuery() }
        report("search \(mode.rawValue) '\(query)' (\(history.unpinnedSearchResultCount) results)", searchTime)
        if let expected, query == HistoryPerformance.rareWord {
          #expect(history.unpinnedSearchResultCount == expected)
          #expect(history.unpinnedItems.first?.title == HistoryPerformance.title(0))
        }
        #expect(history.unpinnedItems.count == min(history.unpinnedSearchResultCount, history.pageSize))
      }
      history.searchQuery = ""
      await history.applySearchQuery()

      // Re-copying the oldest entry finds it as a duplicate although it isn't loaded.
      let oldest = HistoryPerformance.title(count - 1)
      let duplicate = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(oldest.utf8))
      ])
      duplicate.title = oldest
      let (merged, duplicateTime) = HistoryPerformance.measure { history.add(duplicate) }
      report("add duplicate of unloaded item", duplicateTime)
      #expect(merged.item.numberOfCopies == (count - 1) % 7 + 2)
      #expect(history.unpinnedItems.first == merged)

      let fresh = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("fresh copy".utf8))
      ])
      fresh.title = "fresh copy"
      let (_, addTime) = HistoryPerformance.measure { history.add(fresh) }
      report("add new item", addTime)
      #expect(Storage.shared.statistics().itemCount == count + 6)

      Defaults[.historyLimit] = count / 2
      let ((), retentionTime) = HistoryPerformance.measure { history.applyRetention() }
      report("apply limit removing \(count / 2 + 1) items", retentionTime)
      #expect(storage.count() == count / 2 + 5)
      #expect(storage.count(where: "pin IS NOT NULL") == 5)
      #expect(history.pinnedItems.count == 5)
      Defaults[.historyLimit] = HistoryLimit.unlimited

      let ((), clearTime) = HistoryPerformance.measure { history.clear() }
      report("clear unpinned", clearTime)
      #expect(storage.count() == 5)
      #expect(storage.count(where: "pin IS NOT NULL") == 5)
    }
  }
}

// Database queries against an on-disk SQLite store, as used by the app. Serialized with
// the other suites so that their work on the main actor doesn't distort the timings.
extension SharedStateTests {
  @MainActor
  struct HistoryDiskPerformanceTests {
    @Test("Disk store at scale", arguments: HistoryPerformance.sizes)
    func diskStoreAtScale(count: Int) async throws { // swiftlint:disable:this function_body_length
      let report = { HistoryPerformance.report(count, "disk", $0, $1) }
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }

      do {
        let storage = Storage(directory: directory, migratingLegacyStore: false)
        let ((), seedTime) = try HistoryPerformance.measure {
          try HistoryPerformance.seed(count, into: storage)
        }
        report("seed", seedTime)
      }

      // Reopen the store as the app does on launch.
      let storage = Storage(directory: directory, migratingLegacyStore: false)
      let databaseURL = storage.databaseURL
      report("database size MB", Double(storage.statistics().diskUsage) / 1e6)

      let (counts, countTime) = HistoryPerformance.measure {
        (storage.count(), storage.count(where: "pin IS NOT NULL"))
      }
      report("count items", countTime)
      #expect(counts == (count + 5, 5))

      for sortBy in Sorter.By.allCases {
        let (firstPage, firstPageTime) = HistoryPerformance.measure {
          storage.unpinnedItems(offset: 0, limit: 200, sortBy: sortBy)
        }
        report("first page by \(sortBy.rawValue)", firstPageTime)
        #expect(firstPage.count == 200)
        #expect(firstPage.map(\.rowID) == Sorter().sort(firstPage, by: sortBy).map(\.rowID))

        let (deepPage, deepPageTime) = HistoryPerformance.measure {
          storage.unpinnedItems(offset: count / 2, limit: 200, sortBy: sortBy)
        }
        report("page at offset \(count / 2) by \(sortBy.rawValue)", deepPageTime)
        #expect(deepPage.count == 200)
      }

      let (backgroundCount, backgroundTime) = try await HistoryPerformance.measure {
        try await Task.detached {
          let database = try SQLiteDatabase(url: databaseURL, readOnly: true)
          return try database.scalar("SELECT count(*) FROM items WHERE pin IS NULL")
        }.value
      }
      report("first background query", backgroundTime)
      #expect(backgroundCount == Int64(count))

      let (containsCount, containsTime) = HistoryPerformance.measure {
        storage.count(where: "instr(lower(title), ?) > 0", [.text("zzzz")])
      }
      report("first contains query", containsTime)
      #expect(containsCount == 0)

      let search = HistorySearch(databaseURL: databaseURL, sortBy: .lastCopiedAt)
      for (mode, query) in [
        (Search.Mode.exact, HistoryPerformance.rareWord),
        (.exact, "lorem"),
        (.regexp, "entry [0-9]+000 "),
        (.fuzzy, "nedle"),
        (.mixed, HistoryPerformance.rareWord)
      ] {
        let (result, searchTime) = try await HistoryPerformance.measure {
          try await Task.detached { try search.search(query, mode: mode) }.value
        }
        report("search \(mode.rawValue) '\(query)' (\(result.ids.count) results)", searchTime)
        if query == HistoryPerformance.rareWord {
          #expect(result.ids.count == count / 1_000)
        }
      }

      let oldest = try #require(storage.unpinnedItems(offset: count - 1, limit: 1, sortBy: .lastCopiedAt).first)
      let key = try #require(ContentFingerprint.keys(oldest.contentFingerprint).min())
      let (candidates, duplicateTime) = HistoryPerformance.measure { storage.items(containingKey: key) }
      report("duplicate lookup", duplicateTime)
      #expect(candidates.map(\.rowID) == [oldest.rowID])

      // Compare loading one page with materializing the same ordered history in full.
      let (page, pageTime) = HistoryPerformance.measure {
        storage.unpinnedItems(offset: 0, limit: 200, sortBy: .lastCopiedAt)
      }
      let (fullHistory, fullTime) = HistoryPerformance.measure {
        storage.unpinnedItems(offset: 0, limit: count, sortBy: .lastCopiedAt)
      }
      report("warm first page (200 rows)", pageTime)
      report("warm full history", fullTime)
      #expect(fullHistory.count == count)
      #expect(page.map(\.rowID) == fullHistory.prefix(200).map(\.rowID))
    }
  }
}
