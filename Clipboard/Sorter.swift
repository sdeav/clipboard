import AppKit
import Defaults
import Foundation

// swiftlint:disable identifier_name
// swiftlint:disable type_name
nonisolated class Sorter {
  enum By: String, CaseIterable, Identifiable, CustomStringConvertible, Defaults.Serializable {
    case lastCopiedAt
    case firstCopiedAt
    case numberOfCopies

    var id: Self { self }

    var description: String {
      switch self {
      case .lastCopiedAt:
        return NSLocalizedString("LastCopiedAt", tableName: "StorageSettings", comment: "")
      case .firstCopiedAt:
        return NSLocalizedString("FirstCopiedAt", tableName: "StorageSettings", comment: "")
      case .numberOfCopies:
        return NSLocalizedString("NumberOfCopies", tableName: "StorageSettings", comment: "")
      }
    }
  }

  // Database equivalent of `areInIncreasingOrder(_:_:by:)` for unpinned items, as an SQL
  // ORDER BY clause of the items table.
  static func orderBy(_ by: By = Defaults[.sortBy]) -> String {
    switch by {
    case .firstCopiedAt:
      return "first_copied_at DESC, last_copied_at DESC, id DESC"
    case .numberOfCopies:
      return "number_of_copies DESC, last_copied_at DESC, id DESC"
    case .lastCopiedAt:
      return "last_copied_at DESC, id DESC"
    }
  }

  @MainActor
  func sort(_ items: [HistoryItem], by: By = Defaults[.sortBy]) -> [HistoryItem] {
    let sortedUnpinned = items
      .filter { $0.pin == nil }
      .sorted(by: { areInIncreasingOrder($0, $1, by: by) })

    let pinnedItems = items.filter { $0.pin != nil }
    let pinOrder = Defaults[.pinOrder].pins

    var pinnedByPin: [String: HistoryItem] = [:]
    for item in pinnedItems {
      if let pin = item.pin {
        pinnedByPin[pin] = item
      }
    }

    var orderedPinned: [HistoryItem] = pinOrder.compactMap { pinnedByPin[$0] }
    let orderedPinSet = Set(pinOrder)
    orderedPinned += pinnedItems.filter {
      guard let pin = $0.pin else { return false }
      return !orderedPinSet.contains(pin)
    }

    switch Defaults[.pinTo] {
    case .top:
      return orderedPinned + sortedUnpinned
    case .bottom:
      return sortedUnpinned + orderedPinned
    }
  }

  // Ties fall back to the time of last copy, matching `sortDescriptors(by:)`.
  @MainActor
  func areInIncreasingOrder(_ lhs: HistoryItem, _ rhs: HistoryItem, by: By = Defaults[.sortBy]) -> Bool {
    switch by {
    case .firstCopiedAt where lhs.firstCopiedAt != rhs.firstCopiedAt:
      return lhs.firstCopiedAt > rhs.firstCopiedAt
    case .numberOfCopies where lhs.numberOfCopies != rhs.numberOfCopies:
      return lhs.numberOfCopies > rhs.numberOfCopies
    default:
      return lhs.lastCopiedAt > rhs.lastCopiedAt
    }
  }

}
// swiftlint:enable identifier_name
// swiftlint:enable type_name
