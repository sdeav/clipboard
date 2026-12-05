import AppKit
import Defaults
import Foundation
import Testing
@testable import Clipboard

extension SharedStateTests {
  @MainActor
  final class SnippetTests { // swiftlint:disable:this type_body_length
    let savedLimit = Defaults[.historyLimit]
    let savedExpiration = Defaults[.historyExpiration]
    let savedSearchMode = Defaults[.searchMode]
    let history = History.shared
    let snippets = Snippets.shared

    init() throws {
      History.shared.clearAll()
      Snippets.shared.delete(Snippets.shared.all)
      Defaults[.historyLimit] = HistoryLimit.unlimited
      Defaults[.historyExpiration] = .never
      Defaults[.searchMode] = .exact
    }

    deinit {
      SharedStateTests.onMainActor {
        Snippets.shared.delete(Snippets.shared.all)
        History.shared.select(tab: .all)
        History.shared.searchQuery = ""
      }
      Defaults[.historyLimit] = savedLimit
      Defaults[.historyExpiration] = savedExpiration
      Defaults[.searchMode] = savedSearchMode
    }

    // MARK: Editing

    @Test("Creating, editing and deleting snippets")
    func crud() throws {
      let snippet = try #require(snippets.create(.init(name: "  Signature ", content: "Best,\n  Me\n", isCode: false)))
      #expect(snippet.name == "Signature")
      #expect(snippet.content == "Best,\n  Me\n")
      let id = try #require(snippet.rowID)
      #expect(snippets.all.map(\.rowID) == [id])

      let createdAt = snippet.createdAt
      #expect(snippets.update(snippet, with: .init(name: "Sign-off", content: "func f() {}", isCode: true)))
      #expect(snippet.name == "Sign-off")
      #expect(snippet.isCode)
      #expect(snippet.createdAt == createdAt)
      #expect(snippet.updatedAt >= createdAt)

      snippets.delete([snippet])
      #expect(snippets.all.isEmpty)
      #expect(Storage.shared.snippets().isEmpty)
    }

    @Test("Snippets need a name and content")
    func validation() throws {
      #expect(snippets.create(.init(name: " ", content: "text")) == nil)
      #expect(snippets.create(.init(name: "name", content: " \n ")) == nil)
      let snippet = try #require(snippets.create(.init(name: "name", content: "text")))
      #expect(!snippets.update(snippet, with: .init(name: "", content: "other")))
      #expect(snippet.name == "name")
      #expect(snippets.all.count == 1)
    }

    @Test("Snippets are sorted by name")
    func sortedByName() {
      for name in ["beta", "Alpha", "item 10", "item 9"] {
        snippets.create(.init(name: name, content: name))
      }
      #expect(snippets.all.map(\.name) == ["Alpha", "beta", "item 9", "item 10"])
    }

    @Test("Saving a clipboard item as a snippet")
    func draftFromItem() {
      let text = historyItem("\n  let value = compute()\n  return value.map { $0 * 2 }\n")
      let draft = Snippets.draft(from: text)
      #expect(draft.name == "let value = compute()")
      #expect(draft.content == "\n  let value = compute()\n  return value.map { $0 * 2 }\n")
      #expect(draft.isCode)

      let long = Snippets.draft(from: historyItem(String(repeating: "word ", count: 40)))
      #expect(long.name.count <= 61)
      #expect(!long.isCode)
    }

    // MARK: Persistence

    @Test("Snippets survive clearing the history")
    func survivesClearing() throws {
      snippets.create(.init(name: "keep", content: "me"))
      history.add(historyItem("history"))
      let pinned = history.add(historyItem("pinned"))
      history.togglePin(pinned)

      history.clear()
      #expect(snippets.all.map(\.name) == ["keep"])

      history.clearAll()
      #expect(snippets.all.map(\.name) == ["keep"])
      #expect(Storage.shared.snippets().map(\.name) == ["keep"])
      #expect(Storage.shared.statistics().snippetCount == 1)
    }

    @Test("Snippets survive expiration and the history limit")
    func survivesRetention() throws {
      let snippet = try #require(snippets.create(.init(name: "old", content: "snippet")))
      snippet.createdAt = .distantPast
      snippet.updatedAt = .distantPast
      try Storage.shared.save(snippet)
      for index in 0..<5 {
        history.add(historyItem("item \(index)")).item.lastCopiedAt = .distantPast
      }
      Storage.shared.saveIfNeeded()

      Defaults[.historyExpiration] = .week
      Defaults[.historyLimit] = 1
      history.applyRetention()

      #expect(Storage.shared.statistics().itemCount == 0)
      #expect(Storage.shared.snippets().map(\.name) == ["old"])
    }

    @Test("Snippets are stored permanently")
    func persistsOnDisk() throws {
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }

      do {
        let store = Storage(directory: directory, migratingLegacyStore: false)
        try store.save(Snippet(name: "multiline", content: "line 1\nline 2\n\tindented", isCode: true))
      }

      let store = Storage(directory: directory, migratingLegacyStore: false)
      let stored = store.snippets()
      #expect(stored.map(\.name) == ["multiline"])
      #expect(stored.first?.content == "line 1\nline 2\n\tindented")
      #expect(stored.first?.isCode == true)
    }

    // MARK: Search

    @Test("Searching names and contents")
    func search() throws {
      let deploy = try #require(snippets.create(.init(name: "Deploy script", content: "make release")))
      let address = try #require(snippets.create(.init(name: "Address", content: "1 Deploy Street")))
      snippets.create(.init(name: "Unrelated", content: "nothing"))
      let deployID = try #require(deploy.rowID)
      let addressID = try #require(address.rowID)

      let matches = Snippets.search("deploy", in: snippets.all, mode: .exact)
      // Names match before contents.
      #expect(matches.map(\.snippet.rowID) == [deployID, addressID])
      #expect(matches[0].ranges.map { String(deploy.name[$0]) } == ["Deploy"])
      #expect(matches[1].ranges.isEmpty)

      #expect(Snippets.search("^make", in: snippets.all, mode: .regexp).map(\.snippet.rowID) == [deployID])
      #expect(Snippets.search("Adress", in: snippets.all, mode: .fuzzy).first?.snippet.rowID == addressID)
      #expect(Snippets.search("^make", in: snippets.all, mode: .mixed).map(\.snippet.rowID) == [deployID])
      #expect(Snippets.search("zzz", in: snippets.all, mode: .mixed).isEmpty)
      #expect(Snippets.search("", in: snippets.all, mode: .exact).count == 3)
    }

    // MARK: Rows

    @Test("Snippet rows paste the snippet's text")
    func snippetRow() throws {
      let snippet = try #require(snippets.create(.init(name: "Greeting", content: "Hello\n\nWorld", isCode: false)))
      let row = HistoryItemDecorator(snippet: snippet)

      #expect(row.isSnippet)
      #expect(row.title == "Greeting")
      #expect(row.item.text == "Hello\n\nWorld")
      #expect(row.item.contents.map(\.type).contains(NSPasteboard.PasteboardType.snippet.rawValue))
      #expect(row.subtitle == "\(NSLocalizedString("snippet_label", comment: "")) · Hello")
      #expect(AppState.editableText(of: row) == "Hello\n\nWorld")
      // Rows of snippets are never stored as history items.
      #expect(Storage.shared.statistics().itemCount == 0)
    }

    @Test("Snippets can't be pinned or deleted from the popup")
    func rowsAreNotHistoryItems() throws {
      snippets.create(.init(name: "snippet", content: "text"))
      history.select(tab: .snippets)
      let row = try #require(history.snippetItems.first)

      history.togglePin(row)
      #expect(!row.isPinned)
      history.delete(row)
      #expect(snippets.all.count == 1)
      #expect(history.snippetItems == [row])
    }

    @Test("Selecting a snippet marks it as used")
    func selectingMarksUsed() throws {
      let snippet = try #require(snippets.create(.init(name: "snippet", content: "text")))
      history.select(tab: .snippets)
      let row = try #require(history.snippetItems.first)

      history.select(row, flags: [])
      #expect(snippet.lastUsedAt != nil)
    }

    @Test("Snippet rows follow snippet edits")
    func rowsFollowEdits() throws {
      let snippet = try #require(snippets.create(.init(name: "before", content: "text")))
      history.select(tab: .snippets)
      #expect(history.snippetItems.map(\.title) == ["before"])

      snippets.update(snippet, with: .init(name: "after", content: "new text"))
      #expect(history.snippetItems.map(\.title) == ["after"])
      #expect(history.snippetItems.first?.item.text == "new text")

      snippets.delete([snippet])
      #expect(history.snippetItems.isEmpty)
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
