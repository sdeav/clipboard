import AppKit
import Defaults
import Fuse

nonisolated class Search {
  enum Mode: String, CaseIterable, Identifiable, CustomStringConvertible, Defaults.Serializable {
    case exact
    case fuzzy
    case regexp
    case mixed

    var id: Self { self }

    var description: String {
      switch self {
      case .exact:
        return NSLocalizedString("Exact", tableName: "GeneralSettings", comment: "")
      case .fuzzy:
        return NSLocalizedString("Fuzzy", tableName: "GeneralSettings", comment: "")
      case .regexp:
        return NSLocalizedString("Regex", tableName: "GeneralSettings", comment: "")
      case .mixed:
        return NSLocalizedString("Mixed", tableName: "GeneralSettings", comment: "")
      }
    }
  }

  @MainActor
  struct SearchResult: Equatable {
    var score: Double?
    var object: Searchable
    var ranges: [Range<String.Index>] = []
  }

  struct Match {
    var score: Double?
    var ranges: [Range<String.Index>] = []
  }

  typealias Searchable = HistoryItemDecorator

  // Modes tried in order by mixed search until one of them finds something.
  static let mixedModes: [Mode] = [.exact, .regexp, .fuzzy]

  private let fuse = Fuse(threshold: 0.7) // threshold found by trial-and-error
  private let fuzzySearchLimit = 5_000

  @MainActor
  func search(string: String, within: [Searchable], mode: Mode = Defaults[.searchMode]) -> [SearchResult] {
    guard !string.isEmpty else {
      return within.map { SearchResult(object: $0) }
    }

    guard mode != .mixed else {
      for mode in Self.mixedModes {
        let results = search(string: string, within: within, mode: mode)
        if !results.isEmpty {
          return results
        }
      }

      return []
    }

    let match = matcher(for: string, mode: mode)
    let results = within.compactMap { item in
      match(item.title).map { SearchResult(score: $0.score, object: item, ranges: $0.ranges) }
    }

    guard mode == .fuzzy else {
      return results
    }

    return results.sorted(by: { ($0.score ?? 0) < ($1.score ?? 0) })
  }

  // Returns a function matching a single title. Mixed mode depends on the results
  // of all titles, so it is resolved by the caller using `mixedModes`.
  func matcher(for string: String, mode: Mode) -> (String) -> Match? {
    switch mode {
    case .fuzzy:
      let pattern = fuse.createPattern(from: string)
      return { [self] title in fuzzySearch(for: pattern, in: title) }
    case .regexp:
      // Invalid expressions match nothing, as `range(of:options:)` did.
      guard let regex = try? NSRegularExpression(pattern: string) else {
        return { _ in nil }
      }
      return { title in
        regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title))
          .flatMap { Range($0.range, in: title) }
          .map { Match(ranges: [$0]) }
      }
    case .exact, .mixed:
      return { title in
        title.range(of: string, options: .caseInsensitive).map { Match(ranges: [$0]) }
      }
    }
  }

  private func fuzzySearch(for pattern: Fuse.Pattern?, in searchString: String) -> Match? {
    var searchString = searchString
    if searchString.count > fuzzySearchLimit {
      // shortcut to avoid slow search
      let stopIndex = searchString.index(searchString.startIndex, offsetBy: fuzzySearchLimit)
      searchString = "\(searchString[...stopIndex])"
    }

    guard let fuzzyResult = fuse.search(pattern, in: searchString) else {
      return nil
    }

    return Match(
      score: fuzzyResult.score,
      ranges: fuzzyResult.ranges.map {
        let startIndex = searchString.startIndex
        let lowerBound = searchString.index(startIndex, offsetBy: $0.lowerBound)
        let upperBound = searchString.index(startIndex, offsetBy: $0.upperBound + 1)

        return lowerBound..<upperBound
      }
    )
  }
}
