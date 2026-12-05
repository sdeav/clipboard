import Defaults
import Foundation
import Observation

// Creates, edits, deletes and searches snippets. Snippets are few compared to the
// history, so all of them are kept in memory and searched there.
@Observable
final class Snippets {
  static let shared = Snippets()

  struct Draft: Equatable {
    var name = ""
    var content = ""
    var isCode = false

    // Nil unless both a name and some content are given. The name is trimmed,
    // the content is kept as is, including leading whitespace and newlines.
    var validated: Draft? {
      let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty,
            !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return nil
      }

      return Draft(name: name, content: content, isCode: isCode)
    }
  }

  struct Match {
    var snippet: Snippet
    // Matched ranges of the name, used for highlighting.
    var ranges: [Range<String.Index>] = []
  }

  // Sorted by name.
  private(set) var all: [Snippet] = []

  // Loaded snippets keep their instances, which rows and editors hold on to.
  @MainActor
  func load(keeping kept: [Snippet] = []) {
    var instances: [Int64: Snippet] = [:]
    for snippet in all + kept {
      if let id = snippet.rowID {
        instances[id] = snippet
      }
    }
    let snippets = Storage.shared.snippets().map { snippet in
      snippet.rowID.flatMap { instances[$0] } ?? snippet
    }
    all = snippets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  @MainActor
  @discardableResult
  func create(_ draft: Draft) -> Snippet? {
    guard let draft = draft.validated else { return nil }

    let snippet = Snippet(name: draft.name, content: draft.content, isCode: draft.isCode)
    save([snippet])
    return snippet
  }

  @MainActor
  @discardableResult
  func update(_ snippet: Snippet, with draft: Draft) -> Bool {
    guard let draft = draft.validated else { return false }

    snippet.name = draft.name
    snippet.content = draft.content
    snippet.isCode = draft.isCode
    snippet.updatedAt = .now
    save([snippet])
    return true
  }

  @MainActor
  func delete(_ snippets: [Snippet]) {
    guard !snippets.isEmpty else { return }

    try? Storage.shared.delete(snippets)
    didChange()
  }

  @MainActor
  func markUsed(_ snippet: Snippet) {
    snippet.lastUsedAt = .now
    try? Storage.shared.save(snippet)
  }

  // A draft for saving the text of a clipboard item as a snippet.
  @MainActor
  static func draft(from item: HistoryItem) -> Draft {
    let content = item.text ?? item.previewableText
    let firstLine = content
      .split(whereSeparator: \.isNewline)
      .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
      .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""

    return Draft(
      name: firstLine.shortened(to: 60),
      content: content,
      isCode: PreviewTextStyle.detect(content) == .code
    )
  }

  // Matches names before contents, each group in the given order. Fuzzy matches
  // within a group are ordered by score. Mixed mode falls back like history search.
  @MainActor
  static func search(_ query: String, in snippets: [Snippet], mode: Search.Mode) -> [Match] {
    guard !query.isEmpty else {
      return snippets.map { Match(snippet: $0) }
    }

    let search = Search()
    guard mode != .mixed else {
      for mode in Search.mixedModes {
        let matches = self.search(query, in: snippets, mode: mode)
        if !matches.isEmpty {
          return matches
        }
      }

      return []
    }

    let match = search.matcher(for: query, mode: mode)
    var nameMatches: [(match: Match, score: Double)] = []
    var contentMatches: [(match: Match, score: Double)] = []
    for snippet in snippets {
      if let result = match(snippet.name) {
        nameMatches.append((Match(snippet: snippet, ranges: result.ranges), result.score ?? 0))
      } else if let result = match(snippet.content) {
        contentMatches.append((Match(snippet: snippet), result.score ?? 0))
      }
    }

    let ordered = { (matches: [(match: Match, score: Double)]) -> [Match] in
      guard mode == .fuzzy else { return matches.map(\.match) }

      return matches.enumerated()
        .sorted { ($0.element.score, $0.offset) < ($1.element.score, $1.offset) }
        .map(\.element.match)
    }

    return ordered(nameMatches) + ordered(contentMatches)
  }

  @MainActor
  private func save(_ snippets: [Snippet]) {
    for snippet in snippets {
      try? Storage.shared.save(snippet)
    }
    didChange(keeping: snippets)
  }

  @MainActor
  private func didChange(keeping kept: [Snippet] = []) {
    load(keeping: kept)
    History.shared.snippetsDidChange()
  }
}
