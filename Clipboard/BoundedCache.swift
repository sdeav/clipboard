import Foundation

// Least recently used values up to a total cost, e.g. the bytes of decoded thumbnails.
// Unlike `NSCache`, the limit is exact and eviction is deterministic, so that what the app
// keeps in memory doesn't depend on the system's memory pressure.
nonisolated struct BoundedCache<Key: Hashable, Value> {
  private struct Entry {
    var value: Value
    var cost: Int
    var lastAccess: UInt64
  }

  let costLimit: Int
  private(set) var totalCost = 0
  private var entries: [Key: Entry] = [:]
  private var clock: UInt64 = 0

  init(costLimit: Int) {
    self.costLimit = costLimit
  }

  var count: Int { entries.count }

  mutating func value(for key: Key) -> Value? {
    guard var entry = entries[key] else { return nil }

    clock += 1
    entry.lastAccess = clock
    entries[key] = entry
    return entry.value
  }

  func contains(_ key: Key) -> Bool { entries[key] != nil }

  // Values costing more than the whole limit aren't kept.
  mutating func insert(_ value: Value, for key: Key, cost: Int) {
    removeValue(for: key)
    guard cost <= costLimit else { return }

    clock += 1
    entries[key] = Entry(value: value, cost: cost, lastAccess: clock)
    totalCost += cost
    while totalCost > costLimit, let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) {
      removeValue(for: oldest.key)
    }
  }

  mutating func removeValue(for key: Key) {
    guard let entry = entries.removeValue(forKey: key) else { return }

    totalCost -= entry.cost
  }

  mutating func removeAll() {
    entries.removeAll()
    totalCost = 0
  }
}
