// swiftlint:disable file_length
import AppKit.NSRunningApplication
import Defaults
import Foundation
import Logging
import Observation
import Sauce
import Settings

@Observable
class History: ItemsContainer { // swiftlint:disable:this type_body_length
  static let shared = History()
  let logger = Logger(label: "com.sdeav.Clipboard")

  var pasteStack: PasteStack?

  // Navigation order, matching the list: pins, snippets, then the unpinned history,
  // or the pins last when they are shown at the bottom.
  var items: ConcatenatedCollection<HistoryItemDecorator> {
    switch Defaults[.pinTo] {
    case .top:
      ConcatenatedCollection(pinnedItems, snippetItems, unpinnedItems)
    case .bottom:
      ConcatenatedCollection(snippetItems, unpinnedItems, pinnedItems)
    }
  }
  var pinnedItems: [HistoryItemDecorator] {
    guard tab != .snippets else { return [] }
    return searchQuery.isEmpty ? allPinnedItems : filteredPinnedItems
  }
  var unpinnedItems: [HistoryItemDecorator] {
    guard tab != .snippets else { return [] }
    return searchQuery.isEmpty ? allUnpinnedItems : filteredUnpinnedItems
  }
  // Snippets shown in the current tab: all (matching) ones in the Snippets tab, and in
  // the All tab only while searching and at most `allTabSnippetLimit`, so that they
  // never crowd out the recent history.
  private(set) var snippetItems: [HistoryItemDecorator] = []
  private(set) var tab: PopupTab = .history
  static let allTabSnippetLimit = 5
  // Whether the popup is open, from `popupWillOpen` to `popupDidClose`. Rows and the preview
  // load their images once it is, also when they were laid out while it was closed.
  private(set) var isPopupOpen = false

  // Most recent unpinned item regardless of the tab and search.
  var latestItem: HistoryItemDecorator? { allUnpinnedItems.first }
  // First row of the list below the pins.
  var firstListItem: HistoryItemDecorator? { snippetItems.first ?? unpinnedItems.first }
  var availablePins: [String] { pinManager.availablePins }

  var firstPinnedItem: HistoryItemDecorator? { pinnedItems.first }
  var firstUnpinnedItem: HistoryItemDecorator? { unpinnedItems.first }

  var searchQuery: String = "" {
    didSet(previousSearchQuery) {
      guard searchQuery != previousSearchQuery else { return }
      throttler.schedule { [self] in
        let search = updateSearchResults()

        if searchQuery.isEmpty {
          AppState.shared.navigator.select(item: firstListItem)
        } else {
          Task {
            await search?.value
            AppState.shared.navigator.highlightFirst()
          }
        }
      }
    }
  }

  // Unpinned items are loaded from the database in pages of this size as the list scrolls.
  @ObservationIgnored
  var pageSize = 200
  // Unpinned items kept loaded while the popup is closed.
  @ObservationIgnored
  var idleItemLimit = 20
  // Whether `load()` ran, so that the popup's views, made again on every opening, load once.
  @ObservationIgnored
  private(set) var isLoaded = false
  // Whether the database has unpinned items beyond `unpinnedItems` (when not searching).
  private(set) var hasMoreUnpinnedItems = false
  // Number of unpinned items matching the search query, loaded or not.
  var unpinnedSearchResultCount: Int { searchResultIDs.count }

  var pressedShortcutItem: HistoryItemDecorator? {
    guard let event = NSApp.currentEvent else {
      return nil
    }

    let modifierFlags = event.modifierFlags
      .intersection(.deviceIndependentFlagsMask)
      .subtracting(.capsLock)

    guard HistoryItemAction(modifierFlags) != .unknown else {
      return nil
    }

    let key = Sauce.shared.key(for: Int(event.keyCode))
    return items.first { $0.shortcuts.contains(where: { $0.key == key }) }
  }

  private let search = Search()
  private let sorter = Sorter()
  private let throttler = Throttler(delay: .milliseconds(200))
  private let pinManager = PinManager()
  private var allPinnedItems: [HistoryItemDecorator] { pinManager.pinnedItems }
  // Loaded prefix of the unpinned items in sort order.
  private var allUnpinnedItems: [HistoryItemDecorator] = []
  private var filteredPinnedItems: [HistoryItemDecorator] = []
  // Loaded prefix of the unpinned search results.
  private var filteredUnpinnedItems: [HistoryItemDecorator] = []

  // Rows this close to the end of the loaded items trigger loading the next page.
  private static let prefetchDistance = 20
  private static let retentionInterval: Duration = .seconds(60 * 60)

  @ObservationIgnored
  private var searchTask: Task<Void, Never>?
  @ObservationIgnored
  private var searchGeneration = 0
  // All unpinned search results, of which the first `searchResultCursor` are loaded.
  @ObservationIgnored
  private var searchResultIDs: [Int64] = []
  @ObservationIgnored
  private var searchResultCursor = 0
  @ObservationIgnored
  private var searchResultMode: Search.Mode = .exact
  // Decorators of search results that are not among the loaded unpinned items.
  @ObservationIgnored
  private var searchDecorators: [Int64: HistoryItemDecorator] = [:]
  // Rows of the snippets, reused across searches so that selection is kept.
  @ObservationIgnored
  private var snippetDecorators: [ObjectIdentifier: HistoryItemDecorator] = [:]

  // Items copied in this session by the pasteboard change count, used to recognize copies
  // modified by other apps (see `isModified(_:)`). Identifiers rather than the items, and
  // only the most recent ones.
  @ObservationIgnored
  private var sessionLog: [Int: Int64] = [:]
  static let sessionLogLimit = 100

#if DEBUG
  nonisolated static let isRunningUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#endif

  init() {
    #if DEBUG
    guard !Self.isRunningUnitTests else { return }
    #endif

    Task {
      for await _ in Defaults.updates(.pasteByDefault, initial: false) {
        updateShortcuts()
      }
    }

    Task {
      for await _ in Defaults.updates(.sortBy, initial: false) {
        try? await load()
      }
    }

    Task {
      for await _ in Defaults.updates(.pinTo, initial: false) {
        try? await load()
      }
    }

    Task {
      for await _ in Defaults.updates(.showSpecialSymbols, initial: false) {
        await updateTitlesForSpecialSymbols()
      }
    }

    Task {
      for await _ in Defaults.updates(.historyLimit, initial: false) {
        applyRetention()
      }
    }

    Task {
      for await _ in Defaults.updates(.historyExpiration, initial: false) {
        applyRetention()
      }
    }

    // Items expire with time passing, not only when something is copied.
    Task {
      while true {
        try? await Task.sleep(for: Self.retentionInterval)
        applyRetention()
      }
    }

    Task {
      for await _ in Defaults.updates(.imageMaxHeight, initial: false) {
        // Thumbnails are decoded again at the new size.
        ThumbnailCache.shared.removeAll()
      }
    }
  }

  // Loads the pinned items and the first page of unpinned items.
  @MainActor
  func load() async throws {
    Storage.shared.saveIfNeeded()
    let pinned = Storage.shared.pinnedItems()
    pinManager.load(from: sorter.sort(pinned).map { HistoryItemDecorator($0) })
    allUnpinnedItems = []
    hasMoreUnpinnedItems = true
    loadMoreUnpinnedItems()
    filteredPinnedItems = allPinnedItems
    filteredUnpinnedItems = allUnpinnedItems

    applyRetention()
    resetSearchResults()
    Snippets.shared.load()
    snippetDecorators = [:]
    if searchQuery.isEmpty {
      updateSnippetItems()
    } else {
      updateSearchResults()
    }

    updateShortcuts()
    isLoaded = true
  }

  // Switches the list content. The search query is kept and applied to the new tab.
  @MainActor
  func select(tab: PopupTab) {
    guard tab != self.tab else { return }

    self.tab = tab
    updateSnippetItems()
  }

  // Rebuilds snippet rows after snippets were created, edited or deleted.
  @MainActor
  func snippetsDidChange() {
    snippetDecorators = [:]
    updateSnippetItems()
  }

  @MainActor
  func updateSnippetItems() {
    let showsSnippets = tab == .snippets || (tab == .all && !searchQuery.isEmpty)
    guard showsSnippets else {
      snippetItems = []
      updateUnpinnedShortcuts()
      return
    }

    var matches = Snippets.search(searchQuery, in: Snippets.shared.all, mode: Defaults[.searchMode])
    if tab == .all {
      matches = Array(matches.prefix(Self.allTabSnippetLimit))
    }

    snippetItems = matches.map { match in
      let key = ObjectIdentifier(match.snippet)
      let decorator = snippetDecorators[key] ?? HistoryItemDecorator(snippet: match.snippet)
      snippetDecorators[key] = decorator
      decorator.highlight(searchQuery, match.ranges)
      return decorator
    }
    updateUnpinnedShortcuts()
  }

  // Appends the next page of unpinned items from the database.
  @MainActor
  @discardableResult
  func loadMoreUnpinnedItems() -> Int {
    guard hasMoreUnpinnedItems else { return 0 }

    let page = Storage.shared.unpinnedItems(offset: allUnpinnedItems.count, limit: pageSize, sortBy: Defaults[.sortBy])
    hasMoreUnpinnedItems = page.count == pageSize
    let loaded = Set(allUnpinnedItems.map { ObjectIdentifier($0.item) })
    let decorators = page
      .filter { !loaded.contains(ObjectIdentifier($0)) }
      .map { HistoryItemDecorator($0) }
    allUnpinnedItems.append(contentsOf: decorators)
    if searchQuery.isEmpty {
      updateUnpinnedShortcuts()
    }

    return decorators.count
  }

  // Loads the next page once one of the last loaded rows is displayed.
  @MainActor
  func loadMoreIfNeeded(after item: HistoryItemDecorator) {
    if searchQuery.isEmpty {
      guard hasMoreUnpinnedItems, allUnpinnedItems.suffix(prefetchDistance).contains(item) else { return }
      loadMoreUnpinnedItems()
    } else {
      guard searchResultCursor < searchResultIDs.count,
            filteredUnpinnedItems.suffix(prefetchDistance).contains(item) else { return }
      loadMoreSearchResults()
    }
  }

  // Keeps only the most recent `idleItemLimit` unpinned rows loaded while the popup is closed,
  // so that the rows of scrolled pages are released. They are loaded again when it opens.
  @MainActor
  func unloadExtraPages() {
    guard searchQuery.isEmpty, allUnpinnedItems.count > idleItemLimit else { return }

    allUnpinnedItems[idleItemLimit...].forEach(cleanup)
    allUnpinnedItems.removeSubrange(idleItemLimit...)
    filteredUnpinnedItems = allUnpinnedItems
    hasMoreUnpinnedItems = true
  }

  // Loads the first page and the search results unloaded when the popup closed.
  @MainActor
  func popupWillOpen() {
    isPopupOpen = true
    if searchQuery.isEmpty {
      if allUnpinnedItems.count < pageSize, hasMoreUnpinnedItems {
        loadMoreUnpinnedItems()
        filteredUnpinnedItems = allUnpinnedItems
      }
    } else if searchResultIDs.isEmpty {
      updateSearchResults()
    }
  }

  private var prefetchDistance: Int { min(Self.prefetchDistance, max(pageSize / 4, 1)) }

  // Loads unpinned items until `count` of them are available or the history is exhausted.
  @MainActor
  func ensureLoaded(count: Int) {
    while unpinnedItems.count < count {
      if searchQuery.isEmpty {
        guard loadMoreUnpinnedItems() > 0 || hasMoreUnpinnedItems else { return }
      } else {
        guard searchResultCursor < searchResultIDs.count else { return }
        loadMoreSearchResults()
      }
    }
  }

  // Removes unpinned items exceeding the history limit or past the expiration
  // interval. Pinned items are always kept.
  @MainActor
  func applyRetention(protecting protectedItem: HistoryItem? = nil) {
    let limit = HistoryLimit.effective(Defaults[.historyLimit])
    let cutoff = Defaults[.historyExpiration].cutoff()
    guard limit != nil || cutoff != nil else { return }

    withLogging("Applying retention") {
      let ids = try Storage.shared.unpinnedItemsExceedingRetention(
        limit: limit,
        cutoff: cutoff,
        sortBy: Defaults[.sortBy],
        protecting: protectedItem?.pin == nil ? protectedItem?.rowID : nil
      )
      guard !ids.isEmpty else { return }

      removeLoadedItems(Set(ids))
      try Storage.shared.deleteItems(ids)
      updateUnpinnedShortcuts()
    }
  }

  @MainActor
  private func removeLoadedItems(_ ids: Set<Int64>) {
    let isRemoved = { (item: HistoryItemDecorator) in item.item.rowID.map(ids.contains) ?? true }
    allUnpinnedItems.filter(isRemoved).forEach(cleanup)
    filteredUnpinnedItems.filter(isRemoved).forEach(cleanup)
    allUnpinnedItems.removeAll(where: isRemoved)
    filteredUnpinnedItems.removeAll(where: isRemoved)
    for id in ids {
      removeSearchResult(id)
    }
    sessionLog.removeValues { ids.contains($0) }
  }

  // Stores a new copy. A copy of contents already in the history replaces the stored item,
  // taking over its contents, which are already on disk, its pin and its title.
  @discardableResult
  @MainActor
  func add(_ item: HistoryItem) -> HistoryItemDecorator {
    if item.rowID == nil {
      item.refreshContentFingerprint()
    }

    var replacedPinnedItem: HistoryItemDecorator?
    var adoptedItem: HistoryItem?
    let existingHistoryItem = findSimilarItem(item)
    if let existingHistoryItem {
      if isModified(item) == nil {
        adoptedItem = existingHistoryItem
        item.contentFingerprint = existingHistoryItem.contentFingerprint
      }
      item.firstCopiedAt = existingHistoryItem.firstCopiedAt
      item.numberOfCopies += existingHistoryItem.numberOfCopies
      item.pin = existingHistoryItem.pin
      item.title = existingHistoryItem.title
      // Judged by the contents the item keeps, which are the existing ones when adopted.
      if !(adoptedItem ?? item).fromApp {
        item.application = existingHistoryItem.application
      }
      logger.info("Replacing a duplicate history item")
      if let existingDecorator = firstStoredItem(where: { $0.item === existingHistoryItem }) {
        cleanup(existingDecorator)
        allUnpinnedItems.removeAll { $0 == existingDecorator }
        filteredUnpinnedItems.removeAll { $0 == existingDecorator }
        if existingDecorator.isPinned {
          replacedPinnedItem = existingDecorator
        }
      }
      if let id = existingHistoryItem.rowID {
        removeSearchResult(id)
      }
    } else {
      Task {
        Notifier.notify(body: item.title, sound: .write)
      }
    }

    do {
      if let adoptedItem {
        try Storage.shared.insert(item, adoptingContentsOf: adoptedItem)
      } else {
        try Storage.shared.insert(item)
        if let existingHistoryItem {
          try Storage.shared.delete(existingHistoryItem)
        }
      }
    } catch {
      logger.error("Failed to store item: \(String(reflecting: error))")
    }
    ImageProcessor.shared.enqueue(item)

    let itemDecorator: HistoryItemDecorator
    if let pin = item.pin {
      itemDecorator = HistoryItemDecorator(item, shortcuts: KeyShortcut.create(character: pin))
      if let replacedPinnedItem {
        pinManager.replace(replacedPinnedItem, with: itemDecorator)
      } else {
        pinManager.add(itemDecorator)
      }
    } else {
      itemDecorator = HistoryItemDecorator(item)
      insertUnpinned(itemDecorator)
    }

    // Remove exceeding items. Do this after the item is added to avoid removing something
    // if a duplicate was found as then the size already stayed the same.
    Storage.shared.saveIfNeeded()
    logSessionCopy(item)
    applyRetention(protecting: item)

    // While the popup is closed, copies would otherwise accumulate in the loaded rows.
    if AppState.shared.popup.isClosed() {
      unloadExtraPages()
    }

    if searchQuery.isEmpty {
      updateUnpinnedShortcuts()
    } else {
      updateSearchResults()
    }
    return itemDecorator
  }

  @MainActor
  private func withLogging(_ msg: String, _ block: () throws -> Void) {
    func dataCounts() -> String {
      "HistoryItem=\(Storage.shared.count())"
    }

    logger.info("\(msg) Before: \(dataCounts())")
    do {
      try block()
    } catch {
      logger.error("\(msg) failed: \(String(reflecting: error))")
    }
    logger.info("\(msg) After: \(dataCounts())")
  }

  @MainActor
  func clear() {
    withLogging("Clearing history") {
      allUnpinnedItems.forEach(cleanup)
      allUnpinnedItems.removeAll()
      filteredUnpinnedItems.removeAll()
      hasMoreUnpinnedItems = false
      resetSearchResults()
      let pinnedIDs = Set(allPinnedItems.compactMap(\.item.rowID))
      sessionLog.removeValues { !pinnedIDs.contains($0) }

      try Storage.shared.deleteAll(includingPinned: false)
    }

    Clipboard.shared.clear()
    AppState.shared.popup.close()
  }

  @MainActor
  func clearAll() {
    withLogging("Clearing all history") {
      allPinnedItems.forEach(cleanup)
      allUnpinnedItems.forEach(cleanup)
      allUnpinnedItems.removeAll()
      filteredPinnedItems.removeAll()
      filteredUnpinnedItems.removeAll()
      hasMoreUnpinnedItems = false
      resetSearchResults()
      pinManager.removeAll()
      sessionLog.removeAll()

      try Storage.shared.deleteAll(includingPinned: true)
    }

    Clipboard.shared.clear()
    AppState.shared.popup.close()
  }

  @MainActor
  func delete(_ item: HistoryItemDecorator?) {
    // Snippets are deleted in Preferences, never with history items.
    guard let item, !item.isSnippet else { return }

    cleanup(item)
    let id = item.item.rowID
    if let id {
      removeSearchResult(id)
    }
    withLogging("Removing history item") {
      try Storage.shared.delete(item.item)
    }

    pinManager.remove(item)
    allUnpinnedItems.removeAll { $0 == item }
    filteredPinnedItems.removeAll { $0 == item }
    filteredUnpinnedItems.removeAll { $0 == item }
    sessionLog.removeValues { $0 == id }

    updateUnpinnedShortcuts()
  }

  @MainActor
  private func cleanup(_ item: HistoryItemDecorator) {
    item.cleanupImages()
  }

  @MainActor
  func select(_ item: HistoryItemDecorator?, flags modifierFlags: NSEvent.ModifierFlags) {
    guard let item else {
      return
    }

    if let snippet = item.snippet {
      Snippets.shared.markUsed(snippet)
    }

    if modifierFlags.isEmpty {
      AppState.shared.popup.close()
      Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
      if Defaults[.pasteByDefault] {
        Clipboard.shared.paste()
      }
    } else {
      switch HistoryItemAction(modifierFlags) {
      case .copy:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
      case .paste:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
        Clipboard.shared.paste()
      case .pasteWithoutFormatting:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item, removeFormatting: true)
        Clipboard.shared.paste()
      case .unknown:
        return
      }
    }

    Task {
      searchQuery = ""
    }
  }

  @MainActor
  func startPasteStack(selection: inout Selection<HistoryItemDecorator>, flags modifierFlags: NSEvent.ModifierFlags) {
    guard AppState.shared.multiSelectionEnabled else { return }
    guard let item = selection.first else { return }
    PasteStack.initializeIfNeeded()

    let stack = PasteStack(items: selection.items, modifierFlags: modifierFlags)
    pasteStack = stack

    logger.info("Initialising PasteStack with \(stack.items.count) items")

    if modifierFlags.isEmpty {
      AppState.shared.popup.close()
      Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
    } else {
      switch HistoryItemAction(modifierFlags) {
      case .copy:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
      case .paste:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
      case .pasteWithoutFormatting:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item, removeFormatting: true)
        Clipboard.shared.paste()
      case .unknown:
        return
      }
    }

    Task {
      searchQuery = ""
    }
  }

  func handlePasteStack() {
    guard let stack = pasteStack else {
      return
    }

    guard !stack.items.isEmpty else {
      pasteStack = nil
      logger.info("PasteStack is empty")
      return
    }

    stack.items.removeFirst()

    guard let item = stack.items.first else {
      pasteStack = nil
      logger.info("PasteStack is empty")
      return
    }

    logger.info("Copying from PasteStack. \(stack.items.count) items remaining.")

    Task {
      if stack.modifierFlags.isEmpty {
        Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
      } else {
        switch HistoryItemAction(stack.modifierFlags) {
        case .copy:
          Clipboard.shared.copy(item.item)
        case .paste:
          Clipboard.shared.copy(item.item)
        case .pasteWithoutFormatting:
          Clipboard.shared.copy(item.item, removeFormatting: true)
        case .unknown:
          return
        }
      }
    }
  }

  func interruptPasteStack() {
    guard pasteStack != nil else {
      return
    }
    logger.info("Interrupting PasteStack")
    pasteStack = nil
  }

  @MainActor
  func togglePin(_ item: HistoryItemDecorator?) {
    guard let item, !item.isSnippet else { return }

    let wasPinned = item.isPinned
    pinManager.toggle(item)
    guard item.isPinned != wasPinned else { return }

    if wasPinned {
      insertUnpinned(item)
    } else {
      allUnpinnedItems.removeAll { $0 == item }
    }

    searchQuery = ""
    updateUnpinnedShortcuts()
    if item.isUnpinned {
      AppState.shared.navigator.scrollTarget = item.id
    }
  }

  @MainActor
  func movePin(from source: IndexSet, to destination: Int) {
    guard searchQuery.isEmpty else { return }
    pinManager.move(from: source, to: destination)
  }

  @MainActor
  func updatePin(_ item: HistoryItem, to pin: String) {
    guard let itemDecorator = firstStoredItem(where: { $0.item === item }) else { return }

    let wasPinned = itemDecorator.isPinned
    pinManager.updatePin(of: itemDecorator, to: pin)
    if !wasPinned && itemDecorator.isPinned {
      allUnpinnedItems.removeAll { $0 == itemDecorator }
    }
    updateShortcuts()
  }

  // Looks up duplicates in the whole history: the database narrows the candidates down to
  // items sharing a content fingerprint key, which are then compared like before.
  @MainActor
  private func findSimilarItem(_ item: HistoryItem) -> HistoryItem? {
    if let key = item.duplicateLookupKey {
      let duplicate = Storage.shared.items(containingKey: key)
        .sorted { $0.pin != nil && $1.pin == nil }
        .first { $0 !== item && $0.supersedes(item) }
      if let duplicate {
        return duplicate
      }
    } else if let duplicate = firstStoredItem(where: { $0.item !== item && $0.item.supersedes(item) }) {
      return duplicate.item
    }

    return isModified(item)
  }

  @MainActor
  private func isModified(_ item: HistoryItem) -> HistoryItem? {
    guard let modified = item.modified, let id = sessionLog[modified] else {
      return nil
    }

    return Storage.shared.item(id: id)
  }

  @MainActor
  private func logSessionCopy(_ item: HistoryItem) {
    guard let id = item.rowID else { return }

    sessionLog[Clipboard.shared.changeCount] = id
    if sessionLog.count > Self.sessionLogLimit {
      for key in sessionLog.keys.sorted().prefix(sessionLog.count - Self.sessionLogLimit) {
        sessionLog[key] = nil
      }
    }
  }

  // Releases what only the open popup needs: rows loaded by scrolling or searching, the
  // preview image and texts, and the cached contents.
  @MainActor
  func popupDidClose() {
    isPopupOpen = false
    unloadExtraPages()
    if !searchQuery.isEmpty {
      // Searched again when the popup opens.
      resetSearchResults()
      filteredUnpinnedItems.forEach(cleanup)
      filteredUnpinnedItems = []
    }
    HistoryItemDecorator.releasePreviewImages()
    for decorator in Array(allPinnedItems) + allUnpinnedItems + snippetItems {
      decorator.releasePreviewText()
    }
    Storage.shared.releaseCaches()
  }

  // Pinned items are searched in memory, unpinned ones in the whole database on a background
  // connection. The returned task completes once the unpinned results are applied.
  @MainActor
  @discardableResult
  func updateSearchResults() -> Task<Void, Never>? {
    searchTask?.cancel()
    searchGeneration += 1

    let query = searchQuery
    let mode = Defaults[.searchMode]
    filteredPinnedItems = filteredItems(from: search.search(string: query, within: allPinnedItems, mode: mode))
    updateSnippetItems()

    guard !query.isEmpty else {
      resetSearchResults()
      filteredUnpinnedItems = allUnpinnedItems
      updateUnpinnedShortcuts()
      return nil
    }

    updateUnpinnedShortcuts()
    Storage.shared.saveIfNeeded()
    let generation = searchGeneration
    let historySearch = HistorySearch(databaseURL: Storage.shared.databaseURL, sortBy: Defaults[.sortBy])
    let worker = Task.detached(priority: .userInitiated) {
      try? historySearch.search(query, mode: mode)
    }
    searchTask = Task { [weak self] in
      let result = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard let self, let result, generation == searchGeneration else { return }

      applySearchResult(result)
    }

    return searchTask
  }

  // Applies the current search query right away instead of after the throttling delay.
  @MainActor
  func applySearchQuery() async {
    throttler.cancel()
    await updateSearchResults()?.value
  }

  @MainActor
  private func applySearchResult(_ result: HistorySearch.Result) {
    let ids = Set(result.ids)
    searchDecorators = searchDecorators.filter { ids.contains($0.key) }
    searchResultIDs = result.ids
    searchResultCursor = 0
    searchResultMode = result.mode
    filteredUnpinnedItems = []
    loadMoreSearchResults()
    updateUnpinnedShortcuts()
  }

  // Appends the next page of unpinned search results, reusing loaded decorators.
  @MainActor
  private func loadMoreSearchResults() {
    guard searchResultCursor < searchResultIDs.count else { return }

    let end = min(searchResultCursor + pageSize, searchResultIDs.count)
    let pageIDs = Array(searchResultIDs[searchResultCursor..<end])
    searchResultCursor = end

    // Items deleted since the search ran are no longer returned.
    let items = Storage.shared.items(ids: pageIDs)
    let itemsByID = Dictionary(
      items.compactMap { item in item.rowID.map { ($0, item) } },
      uniquingKeysWith: { first, _ in first }
    )
    let loaded = Dictionary(
      allUnpinnedItems.map { (ObjectIdentifier($0.item), $0) },
      uniquingKeysWith: { first, _ in first }
    )

    let match = search.matcher(for: searchQuery, mode: searchResultMode)
    for id in pageIDs {
      let decorator = searchDecorators[id]
        ?? itemsByID[id].map { loaded[ObjectIdentifier($0)] ?? HistoryItemDecorator($0) }
      guard let decorator else { continue }

      searchDecorators[id] = decorator
      decorator.highlight(searchQuery, match(decorator.title)?.ranges ?? [])
      filteredUnpinnedItems.append(decorator)
    }
    updateUnpinnedShortcuts()
  }

  @MainActor
  private func removeSearchResult(_ id: Int64) {
    searchDecorators[id] = nil
    guard let index = searchResultIDs.firstIndex(of: id) else { return }

    searchResultIDs.remove(at: index)
    if index < searchResultCursor {
      searchResultCursor -= 1
    }
  }

  @MainActor
  private func resetSearchResults() {
    searchTask?.cancel()
    searchTask = nil
    for item in filteredUnpinnedItems where item.attributedTitle != nil {
      item.highlight("", [])
    }
    searchResultIDs = []
    searchResultCursor = 0
    searchDecorators = [:]
  }

  private func filteredItems(from results: [Search.SearchResult]) -> [HistoryItemDecorator] {
    results.map { result in
      let item = result.object
      item.highlight(searchQuery, result.ranges)

      return item
    }
  }

  private func firstStoredItem(
    where predicate: (HistoryItemDecorator) -> Bool
  ) -> HistoryItemDecorator? {
    allPinnedItems.first(where: predicate)
      ?? allUnpinnedItems.first(where: predicate)
      ?? filteredUnpinnedItems.first(where: predicate)
  }

  // Inserts the item at its sorted position among the loaded items. An item sorted after
  // all of them while more remain in the database is loaded with its page instead.
  private func insertUnpinned(_ item: HistoryItemDecorator) {
    let sortBy = Defaults[.sortBy]
    var lowerBound = 0
    var upperBound = allUnpinnedItems.count
    while lowerBound < upperBound {
      let middle = (lowerBound + upperBound) / 2
      if sorter.areInIncreasingOrder(item.item, allUnpinnedItems[middle].item, by: sortBy) {
        upperBound = middle
      } else {
        lowerBound = middle + 1
      }
    }

    guard lowerBound < allUnpinnedItems.count || !hasMoreUnpinnedItems else { return }
    allUnpinnedItems.insert(item, at: lowerBound)
  }

  private func updateShortcuts() {
    for item in pinManager.pinnedItems {
      if let pin = item.item.pin {
        item.shortcuts = KeyShortcut.create(character: pin)
      }
    }

    updateUnpinnedShortcuts()
  }

  // Titles of the whole history change, so that search keeps matching what is displayed.
  // Loaded decorators follow their items' titles.
  @MainActor
  private func updateTitlesForSpecialSymbols() async {
    do {
      try await Storage.shared.regenerateTitles()
    } catch {
      logger.error("Failed to update titles: \(String(reflecting: error))")
    }
  }

  // Numbers go to the first rows below the pins: snippets, then the unpinned history.
  private func updateUnpinnedShortcuts() {
    let shortcutItems = (snippetItems + unpinnedItems).filter(\.isVisible)
    for item in shortcutItems {
      item.shortcuts = []
    }

    var index = 1
    for item in shortcutItems.prefix(9) {
      item.shortcuts = KeyShortcut.create(character: String(index))
      index += 1
    }
  }
}
