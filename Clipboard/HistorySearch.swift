import Foundation

// Searches the titles of all unpinned items in the database rather than only the loaded ones.
// It uses a read-only connection of its own, so it can run off the main actor without blocking
// the popup, and reads the titles in batches, so the history is never loaded into memory.
nonisolated struct HistorySearch: Sendable {
  struct Result: Sendable {
    // Matching items in display order: sorted by `sortBy`, or by score for fuzzy search.
    var ids: [Int64]
    // Mode that produced the results, which differs from the requested one in mixed mode.
    var mode: Search.Mode
  }

  static let batchSize = 2_000

  let databaseURL: URL
  let sortBy: Sorter.By

  func search(_ query: String, mode: Search.Mode) throws -> Result {
    guard mode != .mixed else {
      for mode in Search.mixedModes {
        let ids = try matches(query, mode: mode)
        if !ids.isEmpty {
          return Result(ids: ids, mode: mode)
        }
      }

      return Result(ids: [], mode: .exact)
    }

    return Result(ids: try matches(query, mode: mode), mode: mode)
  }

  private func matches(_ query: String, mode: Search.Mode) throws -> [Int64] {
    let database = try SQLiteDatabase(url: databaseURL, readOnly: true)
    try database.execute("PRAGMA cache_size = -1024")

    // Titles are matched a batch at a time on all cores, so that only one batch of
    // titles is held in memory.
    var matches: [(id: Int64, score: Double)] = []
    var batch: [(id: Int64, title: String)] = []
    batch.reserveCapacity(Self.batchSize)
    try database.forEach("SELECT id, title FROM items WHERE pin IS NULL ORDER BY \(Sorter.orderBy(sortBy))") { row in
      try Task.checkCancellation()
      batch.append((row.int64(0), row.string(1)))
      if batch.count == Self.batchSize {
        matches += Self.match(batch, query: query, mode: mode)
        batch.removeAll(keepingCapacity: true)
      }
    }
    matches += Self.match(batch, query: query, mode: mode)

    guard mode == .fuzzy else {
      return matches.map(\.id)
    }

    // Keep the history order between equal scores.
    return matches.enumerated()
      .sorted { ($0.element.score, $0.offset) < ($1.element.score, $1.offset) }
      .map(\.element.id)
  }

  // Matches the titles in contiguous chunks, one per core, keeping their order.
  // Every chunk gets its own matcher, as the fuzzy matcher is not thread-safe.
  static func match(
    _ titles: [(id: Int64, title: String)],
    query: String,
    mode: Search.Mode
  ) -> [(id: Int64, score: Double)] {
    guard !titles.isEmpty else { return [] }

    let chunkCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, titles.count / 100))
    let chunkSize = (titles.count + chunkCount - 1) / chunkCount
    var chunks = [[(id: Int64, score: Double)]](repeating: [], count: chunkCount)
    chunks.withUnsafeMutableBufferPointer { chunks in
      DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
        let match = Search().matcher(for: query, mode: mode)
        var matches: [(id: Int64, score: Double)] = []
        for (id, title) in titles[(chunk * chunkSize)..<min((chunk + 1) * chunkSize, titles.count)] {
          if let result = match(title) {
            matches.append((id, result.score ?? 0))
          }
        }
        chunks[chunk] = matches
      }
    }

    return chunks.flatMap { $0 }
  }
}
