import Defaults
import Foundation

// Maximum number of unpinned history items. Pinned items never count towards the limit.
nonisolated enum HistoryLimit {
  static let unlimited = 0
  static let presets = [1_000, 10_000, 50_000]

  // Returns nil when the history is unlimited.
  static func effective(_ value: Int) -> Int? {
    value > 0 ? value : nil
  }
}

// Unpinned items that were last copied before the expiration interval are removed.
nonisolated enum HistoryExpiration: Int, CaseIterable, Identifiable, CustomStringConvertible, Defaults.Serializable {
  case never = 0
  case week = 7
  case month = 30
  case quarter = 90
  case year = 365

  var id: Self { self }

  var description: String {
    switch self {
    case .never:
      return NSLocalizedString("ExpirationNever", tableName: "StorageSettings", comment: "")
    case .week:
      return NSLocalizedString("Expiration7Days", tableName: "StorageSettings", comment: "")
    case .month:
      return NSLocalizedString("Expiration30Days", tableName: "StorageSettings", comment: "")
    case .quarter:
      return NSLocalizedString("Expiration90Days", tableName: "StorageSettings", comment: "")
    case .year:
      return NSLocalizedString("Expiration1Year", tableName: "StorageSettings", comment: "")
    }
  }

  // Items last copied before the returned date are expired.
  func cutoff(from now: Date = .now) -> Date? {
    guard self != .never else { return nil }

    return Calendar.current.date(byAdding: .day, value: -rawValue, to: now)
  }
}

// Largest binary payload (e.g. PDF or application-specific data) stored for a copy.
// Text, file references, images and screenshots are not subject to the limit.
nonisolated enum BinaryPayloadLimit: Int, CaseIterable, Identifiable, CustomStringConvertible, Defaults.Serializable {
  case oneMB = 1
  case twoMB = 2
  case fiveMB = 5
  case tenMB = 10
  case unlimited = 0

  var id: Self { self }

  // Decimal megabytes to match sizes shown by Finder and ByteCountFormatter.
  var bytes: Int? {
    self == .unlimited ? nil : rawValue * 1_000_000
  }

  var description: String {
    guard let bytes else {
      return NSLocalizedString("PayloadLimitUnlimited", tableName: "StorageSettings", comment: "")
    }

    return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }
}
