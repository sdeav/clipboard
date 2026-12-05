import AppKit
import Defaults
import Testing
@testable import Clipboard

// Memory and CPU of the process while it does what the app does all day, through the same
// code: copies are put on a pasteboard and captured by `Clipboard.checkForChangesInPasteboard()`,
// stored, processed in the background (thumbnails), browsed, previewed,
// searched and deleted. Samples are taken without asking the allocator to return memory, like
// Activity Monitor sees them, and printed as "E2E|<scenario>|<step>|footprint|live heap|resident"
// lines. The checks use the live heap, as the test host's footprint depends on every test that
// ran before.
//
// - footprint: `phys_footprint`, the "Memory" column of Activity Monitor.
// - live heap: bytes of heap allocations in use, i.e. what the process still references,
//   without ImageIO's purgeable caches.
// - resident: `resident_size`, the "Real Memory" column, which includes clean pages such as
//   mapped frameworks and files that the system can reclaim at any time.
enum ProcessMemory {
  struct Sample {
    var footprint: Double
    var resident: Double
    // Bytes of live heap allocations: what is still referenced, without the pages the
    // allocator keeps for reuse, which make footprint vary with what ran before.
    var referenced: Double = 0
  }

  static func sample() -> Sample {
    var info = task_vm_info_data_t()
    var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
      }
    }
    var heap = malloc_statistics_t()
    malloc_zone_statistics(nil, &heap)
    // ImageIO caches decoded images in purgeable memory, which the system takes back at once
    // and which then holds no pages, but still counts as in use.
    var purgeable = malloc_statistics_t()
    malloc_zone_statistics(malloc_default_purgeable_zone(), &purgeable)
    return Sample(
      footprint: Double(info.phys_footprint) / 1_048_576,
      resident: Double(info.resident_size) / 1_048_576,
      referenced: Double(heap.size_in_use - purgeable.size_in_use) / 1_048_576
    )
  }

  // Lets pending main actor work and autoreleased objects go.
  @MainActor
  static func settled() async -> Sample {
    for _ in 0..<5 {
      autoreleasepool {}
      try? await Task.sleep(for: .milliseconds(40))
      await Task.yield()
    }
    return sample()
  }

  // CPU use of the process in percent of one core while it waits for `duration`.
  @MainActor
  static func idleCPU(over duration: Duration) async -> Double {
    let start = cpuTime()
    let clock = ContinuousClock.now
    try? await Task.sleep(for: duration)
    let elapsed = ContinuousClock.now - clock
    return (cpuTime() - start) / (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * 100
  }

  // CPU time of the process in seconds.
  static func cpuTime() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }
}

// Screenshots of a Retina display with text on them, cached across runs as they take a while
// to encode.
enum ScreenshotFixtures {
  static let width = 5_030
  static let height = 3_080
  private static let directory = FileManager.default.temporaryDirectory
    .appending(path: "ScreenshotFixtures-\(UUID())", directoryHint: .isDirectory)

  static func url(_ index: Int) -> URL {
    directory.appending(path: "screenshot-\(index).png")
  }

  static func prepare(count: Int) throws {
    try FileManager.default.createDirectory(at: url(0).deletingLastPathComponent(), withIntermediateDirectories: true)
    for index in 0..<count where !FileManager.default.fileExists(atPath: url(index).path) {
      try autoreleasepool {
        try make(index).write(to: url(index))
      }
    }
  }

  static func data(_ index: Int) throws -> Data {
    try Data(contentsOf: url(index))
  }

  private static func make(_ index: Int) -> Data {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width / 2, height: height / 2)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let bounds = NSRect(origin: .zero, size: rep.size)
    NSGradient(
      starting: NSColor(calibratedHue: CGFloat(index % 12) / 12, saturation: 0.25, brightness: 0.97, alpha: 1),
      ending: .white
    )?.draw(in: bounds, angle: 90)
    var seed = UInt64(index + 1) &* 6_364_136_223_846_793_005
    for line in 0..<28 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let text = "Screenshot \(index) line \(line): build \(seed % 100_000) finished in \(seed % 97) seconds"
      text.draw(
        at: NSPoint(x: 60 + CGFloat(seed % 400), y: bounds.height - 80 - CGFloat(line) * 52),
        withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.black]
      )
      NSColor(calibratedWhite: CGFloat(seed % 255) / 255, alpha: 1).setFill()
      NSRect(x: 1_800 + CGFloat(seed % 500), y: CGFloat((seed >> 20) % 1_400), width: 260, height: 32).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
  }
}

extension SharedStateTests {
  @MainActor
  final class EndToEndMemoryTests {
    let history = History.shared
    let saved: (limit: Int, expiration: HistoryExpiration, ignoredApps: [String], allExcept: Bool,
                types: Set<NSPasteboard.PasteboardType>, searchMode: Search.Mode, sortBy: Sorter.By)

    init() {
      saved = (Defaults[.historyLimit], Defaults[.historyExpiration], Defaults[.ignoredApps],
               Defaults[.ignoreAllAppsExceptListed], Defaults[.enabledPasteboardTypes],
               Defaults[.searchMode], Defaults[.sortBy])
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.ignoredApps] = []
      Defaults[.ignoreAllAppsExceptListed] = false
      Defaults[.enabledPasteboardTypes] = Set(StorageType.all.types)
      Defaults[.sortBy] = .lastCopiedAt
    }

    deinit {
      let saved = saved
      SharedStateTests.onMainActor {
        Defaults[.historyLimit] = saved.limit
        Defaults[.historyExpiration] = saved.expiration
        Defaults[.ignoredApps] = saved.ignoredApps
        Defaults[.ignoreAllAppsExceptListed] = saved.allExcept
        Defaults[.enabledPasteboardTypes] = saved.types
        Defaults[.searchMode] = saved.searchMode
        Defaults[.sortBy] = saved.sortBy
      }
    }

    // A clipboard monitor of its own on a private pasteboard, wired to the history like the
    // app's, so that the user's clipboard is left alone.
    final class Capture {
      let pasteboard = NSPasteboard(name: NSPasteboard.Name("ClipboardE2E-\(UUID().uuidString)"))
      let clipboard: Clipboard

      @MainActor
      init() {
        clipboard = Clipboard(pasteboard: pasteboard)
        clipboard.onNewCopy { History.shared.add($0) }
      }

      deinit {
        pasteboard.releaseGlobally()
      }

      // Each copy is captured in an autorelease pool of its own, like the app does from the
      // timer of the run loop.
      @MainActor
      func copy(text: String) {
        autoreleasepool {
          pasteboard.clearContents()
          pasteboard.setString(text, forType: .string)
          clipboard.checkForChangesInPasteboard()
        }
      }

      @MainActor
      func copy(png: Data) {
        autoreleasepool {
          pasteboard.clearContents()
          pasteboard.setData(png, forType: .png)
          clipboard.checkForChangesInPasteboard()
        }
      }
    }

    private func report(_ scenario: String, _ step: String, _ sample: ProcessMemory.Sample, base: ProcessMemory.Sample) {
      print(String(
        format: "E2E|%@|%@|footprint %.1f MB (%+.1f)|live heap %.1f MB (%+.1f)|resident %.1f MB (%+.1f)",
        scenario, step,
        sample.footprint, sample.footprint - base.footprint, sample.referenced, sample.referenced - base.referenced,
        sample.resident, sample.resident - base.resident
      ))
    }

    @Test("Repeated text copies keep memory flat")
    func repeatedTextCopies() async throws {
      try await TestStorage.with { storage in
        let capture = Capture()
        // Rounds of 500 copies. The allocator's pages fill up during the first rounds, so the
        // later ones show whether copies keep memory.
        let base = await ProcessMemory.settled()
        var rounds: [ProcessMemory.Sample] = []
        for round in 1...4 {
          for index in 0..<500 {
            capture.copy(text: "Copied text \(round)-\(index) " + String(repeating: "lorem ipsum dolor sit amet ", count: 40))
          }
          history.popupDidClose()
          rounds.append(await ProcessMemory.settled())
          report("text copies", "\(round * 500) copies", rounds[round - 1], base: base)
        }

        #expect(storage.count() == 2_000)
        let growth = rounds[3].referenced - rounds[1].referenced
        print(String(format: "E2E|text copies|growth from 1000 to 2000 copies|%.1f MB", growth))
        #expect(growth < 4)
        #expect(history.unpinnedItems.count <= history.idleItemLimit)
      }
    }

    @Test("Screenshots, previews, search and deletion keep memory bounded")
    func screenshotsPreviewsSearchAndDeletion() async throws {
      try ScreenshotFixtures.prepare(count: 100)
      try await TestStorage.with { storage in
        let capture = Capture()
        let scenario = "screenshots"
        for index in 0..<10 {
          capture.copy(text: "warm up \(index)")
        }
        let base = await ProcessMemory.settled()
        report(scenario, "base", base, base: base)
        // The test host polls the general pasteboard like the app, which is the baseline.
        let baselineCPU = await ProcessMemory.idleCPU(over: .seconds(5))

        // Captures, thumbnails made in the background, popup closed in between.
        var samples: [Int: ProcessMemory.Sample] = [:]
        for index in 0..<100 {
          try autoreleasepool {
            capture.copy(png: try ScreenshotFixtures.data(index))
          }
          if [10, 50, 100].contains(index + 1) {
            await ImageProcessor.shared.waitUntilIdle()
            history.popupDidClose()
            samples[index + 1] = await ProcessMemory.settled()
            report(scenario, "\(index + 1) screenshots", samples[index + 1]!, base: base)
          }
        }
        #expect(storage.count() == 110)
        #expect(TestStorage.payloadFiles(storage).count == 100)
        #expect(TestStorage.thumbnailFiles(storage).count == 100)
        // Only lightweight data is in the database.
        let databaseSize = (try? storage.databaseURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        #expect(databaseSize < 2_000_000)

        // Browsing: the list shows rows a screen at a time with their thumbnails, and the
        // preview follows the selection through every screenshot.
        history.popupWillOpen()
        history.ensureLoaded(count: 110)
        let rows = history.unpinnedItems
        for start in stride(from: 0, to: rows.count, by: 12) {
          for row in rows[start..<min(start + 12, rows.count)] {
            row.ensureThumbnailImage()
          }
          try? await Task.sleep(for: .milliseconds(30))
        }
        for row in rows where row.hasImage {
          _ = await row.asyncGetPreviewImage()
          _ = row.previewText
        }
        let browsing = await ProcessMemory.settled()
        report(scenario, "browsing 100 previews (open)", browsing, base: base)
        history.popupDidClose()
        let browsed = await ProcessMemory.settled()
        report(scenario, "after browsing (closed)", browsed, base: base)

        // Every search mode over the whole history.
        for mode in [Search.Mode.exact, .fuzzy, .regexp, .mixed] {
          Defaults[.searchMode] = mode
          history.searchQuery = mode == .regexp ? "warm up [0-9]" : "warm"
          await history.applySearchQuery()
          #expect(history.unpinnedSearchResultCount == 10)
        }
        history.searchQuery = ""
        await history.applySearchQuery()
        history.popupDidClose()
        let searched = await ProcessMemory.settled()
        report(scenario, "after searching (closed)", searched, base: base)

        // Deleting half of the screenshots removes their files.
        history.popupWillOpen()
        history.ensureLoaded(count: 110)
        for row in history.unpinnedItems.filter(\.hasImage).prefix(50) {
          history.delete(row)
        }
        #expect(TestStorage.payloadFiles(storage).count == 50)
        #expect(TestStorage.thumbnailFiles(storage).count == 50)
        history.popupDidClose()
        let deleted = await ProcessMemory.settled()
        report(scenario, "after deleting 50", deleted, base: base)

        // Idle: once the work of the deletions is done, nothing is scheduled, so the process
        // uses no more CPU than before the screenshots.
        await ImageProcessor.shared.waitUntilIdle()
        try? await Task.sleep(for: .seconds(5))
        let cpu = await ProcessMemory.idleCPU(over: .seconds(10))
        let idle = await ProcessMemory.settled()
        report(scenario, "idle", idle, base: base)
        print(String(format: "E2E|%@|idle CPU|%.3f %% (before the screenshots %.3f %%)", scenario, cpu, baselineCPU))

        // Memory doesn't grow with the number of screenshots.
        let growth = samples[100]!.referenced - samples[10]!.referenced
        print(String(format: "E2E|%@|growth from 10 to 100 screenshots|%.1f MB", scenario, growth))
        #expect(growth < 8)
        #expect(samples[100]!.referenced - base.referenced < 20)
        // One preview image of the popup's size stays decoded while it is open.
        #expect(browsing.referenced - samples[100]!.referenced < 40)
        #expect(browsed.referenced - samples[100]!.referenced < 8)
        #expect(idle.referenced - base.referenced < 20)
        #expect(cpu < baselineCPU + 0.2)
      }
    }

    @Test("A history of 100,000 items is browsed and searched without loading it")
    func largeHistory() async throws {
      try await TestStorage.with { storage in
        let scenario = "100k history"
        let base = await ProcessMemory.settled()

        @MainActor func seed(_ range: Range<Int>) throws {
          try storage.database.transaction {
            for index in range {
              let text = "Entry \(index) " + String(repeating: "lorem ipsum ", count: index % 8 + 2)
              let date = Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(index))
              try storage.database.run(
                """
                INSERT INTO items (first_copied_at, last_copied_at, number_of_copies, title, fingerprint)
                VALUES (?, ?, 1, ?, '')
                """,
                .date(date), .date(date), .text(text)
              )
              let id = storage.database.lastInsertRowID
              let value = Data(text.utf8)
              try storage.database.run(
                "INSERT INTO contents (item_id, position, type, value, byte_count, digest) VALUES (?, 0, ?, ?, ?, ?)",
                .integer(id), .text(NSPasteboard.PasteboardType.string.rawValue), .blob(value),
                .integer(Int64(value.count)), .text(ContentFingerprint.digest(value))
              )
              let key = ContentFingerprint.key(type: NSPasteboard.PasteboardType.string.rawValue, value: value)
              try storage.database.run("UPDATE items SET fingerprint = ? WHERE id = ?", .text("|\(key)|"), .integer(id))
              try storage.database.run("INSERT INTO content_keys (key, item_id) VALUES (?, ?)", .text(key), .integer(id))
            }
          }
        }

        // Browses, searches in every mode and closes the popup. Returns the memory afterwards.
        @MainActor func exercise(_ label: String, expectedCount: Int, expectedCopies: Int) async throws -> ProcessMemory.Sample {
          var clock = ContinuousClock.now
          try await history.load()
          history.popupWillOpen()
          print("E2E|\(scenario)|\(label)|load|\(ContinuousClock.now - clock)")
          clock = .now
          history.ensureLoaded(count: 2_000)
          print("E2E|\(scenario)|\(label)|scroll 2000 rows|\(ContinuousClock.now - clock)")
          #expect(history.unpinnedItems.count >= 2_000)

          for (mode, query) in [(Search.Mode.exact, "Entry 4242 "), (.fuzzy, "ntry 4242"), (.regexp, "^Entry 4242 "), (.mixed, "Entry 4242 ")] {
            Defaults[.searchMode] = mode
            clock = .now
            history.searchQuery = query
            await history.applySearchQuery()
            print("E2E|\(scenario)|\(label)|search \(mode)|\(ContinuousClock.now - clock)|\(history.unpinnedSearchResultCount) results")
            #expect(history.unpinnedSearchResultCount >= 1)
            #expect(history.unpinnedItems.count <= history.pageSize)
          }
          Defaults[.searchMode] = .fuzzy
          history.searchQuery = "lorem"
          await history.applySearchQuery()
          #expect(history.unpinnedSearchResultCount == expectedCount)
          #expect(history.unpinnedItems.count <= history.pageSize)
          history.searchQuery = ""
          await history.applySearchQuery()

          clock = .now
          let copy = history.add(TestStorage.text("Entry 7 " + String(repeating: "lorem ipsum ", count: 9)))
          print("E2E|\(scenario)|\(label)|duplicate copy|\(ContinuousClock.now - clock)")
          #expect(copy.item.numberOfCopies == expectedCopies)

          history.popupDidClose()
          let sample = await ProcessMemory.settled()
          report(scenario, "\(label) (closed)", sample, base: base)
          return sample
        }

        try seed(0..<10_000)
        let small = try await exercise("10k items", expectedCount: 10_000, expectedCopies: 2)
        try seed(10_000..<100_000)
        let large = try await exercise("100k items", expectedCount: 100_000, expectedCopies: 3)
        #expect(storage.count() == 100_000)

        let growth = large.referenced - small.referenced
        print(String(format: "E2E|%@|growth from 10k to 100k items|%.1f MB", scenario, growth))
        #expect(growth < 8)
        #expect(history.unpinnedItems.count <= history.idleItemLimit)
      }
    }
  }
}
