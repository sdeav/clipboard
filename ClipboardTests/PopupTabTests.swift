import AppKit
import Defaults
import Sauce
import Testing
@testable import Clipboard

extension SharedStateTests {
  @MainActor
  final class PopupTabTests {
    let savedSearchMode = Defaults[.searchMode]
    let savedPinTo = Defaults[.pinTo]
    let savedPasteByDefault = Defaults[.pasteByDefault]
    let history = History.shared
    let snippets = Snippets.shared

    init() {
      History.shared.clearAll()
      Snippets.shared.delete(Snippets.shared.all)
      History.shared.select(tab: .all)
      Defaults[.searchMode] = .exact
      Defaults[.pinTo] = .top
      Defaults[.pasteByDefault] = false
    }

    deinit {
      SharedStateTests.onMainActor {
        Snippets.shared.delete(Snippets.shared.all)
        History.shared.select(tab: .all)
        History.shared.searchQuery = ""
      }
      Defaults[.searchMode] = savedSearchMode
      Defaults[.pinTo] = savedPinTo
      Defaults[.pasteByDefault] = savedPasteByDefault
    }

    @Test("All shows the history without a query")
    func allWithoutQuery() async {
      let item = history.add(historyItem("recent copy"))
      snippets.create(.init(name: "recent snippet", content: "text"))
      await setQuery("")

      #expect(history.tab == .all)
      #expect(history.snippetItems.isEmpty)
      #expect(history.items.toArray() == [item])
    }

    @Test("All searches history and snippets")
    func allWithQuery() async throws {
      let item = history.add(historyItem("match in history"))
      history.add(historyItem("other"))
      snippets.create(.init(name: "match in snippet", content: "text"))
      snippets.create(.init(name: "other snippet", content: "no"))
      let pinned = history.add(historyItem("pinned match"))
      history.togglePin(pinned)

      await setQuery("match")

      #expect(history.items.map(\.title) == ["pinned match", "match in snippet", "match in history"])
      #expect(history.items.contains(item))
      // Number shortcuts go to the first rows below the pins, snippets included.
      #expect(history.snippetItems.first?.shortcuts.first?.key == .one)
      #expect(item.shortcuts.first?.key == .two)
    }

    @Test("All limits the snippets shown while searching")
    func allLimitsSnippets() async {
      for index in 0..<8 {
        snippets.create(.init(name: "match \(index)", content: "text"))
      }
      for index in 0..<8 {
        history.add(historyItem("match history \(index)"))
      }

      await setQuery("match")
      #expect(history.snippetItems.count == History.allTabSnippetLimit)
      #expect(history.unpinnedItems.count == 8)

      history.select(tab: .snippets)
      #expect(history.snippetItems.count == 8)
    }

    @Test("History searches only the clipboard history")
    func historyTab() async {
      history.add(historyItem("match in history"))
      snippets.create(.init(name: "match in snippet", content: "text"))
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)

      history.select(tab: .history)
      await setQuery("match")
      #expect(history.items.map(\.title) == ["match in history"])

      await setQuery("")
      #expect(history.items.map(\.title) == ["pinned", "match in history"])
    }

    @Test("Snippets lists only snippets, including content matches")
    func snippetsTab() async {
      history.add(historyItem("match in history"))
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)
      snippets.create(.init(name: "b snippet", content: "match in content"))
      snippets.create(.init(name: "a snippet", content: "text"))

      history.select(tab: .snippets)
      await setQuery("")
      #expect(history.items.map(\.title) == ["a snippet", "b snippet"])
      #expect(history.items.allSatisfy { $0.isSnippet })

      await setQuery("match")
      #expect(history.items.map(\.title) == ["b snippet"])
    }

    @Test("Pins stay independent of snippets")
    func pinsAreIndependent() async {
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)
      let pin = pinned.item.pin
      snippets.create(.init(name: "snippet", content: "pinned"))

      history.select(tab: .snippets)
      history.select(tab: .all)
      #expect(history.pinnedItems == [pinned])
      #expect(pinned.item.pin == pin)
      #expect(history.availablePins.count == HistoryItem.supportedPins.count - 1)
    }

    @Test("Pins at the bottom stay last")
    func pinsAtBottom() async {
      Defaults[.pinTo] = .bottom
      let pinned = history.add(historyItem("pinned match"))
      history.togglePin(pinned)
      history.add(historyItem("history match"))
      snippets.create(.init(name: "snippet match", content: "text"))

      await setQuery("match")
      #expect(history.items.map(\.title) == ["snippet match", "history match", "pinned match"])
    }

    @Test("Tabs cycle in both directions")
    func cycling() {
      #expect(PopupTab.all.next == .history)
      #expect(PopupTab.history.next == .snippets)
      #expect(PopupTab.snippets.next == .all)
      #expect(PopupTab.all.previous == .snippets)
      #expect(PopupTab.snippets.previous == .history)
    }

    @Test("Switching tabs selects the first row")
    func switchingSelectsFirstRow() async {
      history.add(historyItem("history"))
      snippets.create(.init(name: "snippet", content: "text"))
      await setQuery("")

      AppState.shared.selectTab(.snippets)
      #expect(AppState.shared.navigator.leadHistoryItem?.title == "snippet")
      AppState.shared.selectTab(.history)
      #expect(AppState.shared.navigator.leadHistoryItem?.title == "history")
    }

    @Test("Keyboard chords")
    func keyChords() {
      let chords: [(Key, NSEvent.ModifierFlags, KeyChord)] = [
        (.tab, [], .nextTab),
        (.tab, [.control], .nextTab),
        (.tab, [.shift], .previousTab),
        (.tab, [.control, .shift], .previousTab),
        (.return, [.control], .editBeforePaste),
        (.keypadEnter, [.control], .editBeforePaste),
        (.return, [], .selectCurrentItem),
        (.return, [.option], .selectCurrentItem),
        (.return, [.command], .selectCurrentItem),
        (.downArrow, [], .moveToNext),
        (.upArrow, [], .moveToPrevious),
        (.escape, [], .close),
        (.comma, [.command], .openPreferences)
      ]
      for (key, modifiers, chord) in chords {
        #expect(KeyChord(key, modifiers) == chord, "\(key) \(modifiers)")
      }
    }

    @Test("Paste actions follow the modifier keys")
    func pasteActions() {
      Defaults[.pasteByDefault] = false
      #expect(HistoryItemAction([.command]) == .copy)
      #expect(HistoryItemAction([.option]) == .paste)
      Defaults[.pasteByDefault] = true
      #expect(HistoryItemAction([.command]) == .paste)
      #expect(HistoryItemAction([.option]) == .copy)
      #expect(HistoryItemAction([.control]) == .unknown)
    }

    @Test("Edit before paste uses text only")
    func editableText() throws {
      let text = history.add(historyItem("some text"))
      #expect(AppState.editableText(of: text) == "some text")

      let image = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: Data([0x89]))
      ])
      #expect(AppState.editableText(of: HistoryItemDecorator(image)) == nil)

      let file = HistoryItem(contents: [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.fileURL.rawValue,
          value: URL(fileURLWithPath: "/tmp/file.txt").dataRepresentation
        ),
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("file.txt".utf8))
      ])
      #expect(AppState.editableText(of: HistoryItemDecorator(file)) == nil)
    }

    @Test("Preview shows exact copy times")
    func exactTimestamp() {
      let date = Date(timeIntervalSince1970: 1_000_000_007)
      let formatted = PreviewItemView.exactTimestamp(date)
      let seconds = Calendar.current.component(.second, from: date)
      #expect(formatted.contains(String(format: ":%02d", seconds)))
    }

    private func setQuery(_ query: String) async {
      history.searchQuery = query
      await history.applySearchQuery()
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
