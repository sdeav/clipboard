import Foundation

// Content shown in the popup list. The popup always opens on `history`.
enum PopupTab: String, CaseIterable, Identifiable {
  // Recent history; matching snippets are added while searching.
  case all
  // Clipboard history only.
  case history
  // Snippets only.
  case snippets

  var id: Self { self }

  var title: String {
    switch self {
    case .all:
      return NSLocalizedString("tab_all", comment: "")
    case .history:
      return NSLocalizedString("tab_history", comment: "")
    case .snippets:
      return NSLocalizedString("tab_snippets", comment: "")
    }
  }

  var next: PopupTab {
    let tabs = Self.allCases
    return tabs[(tabs.firstIndex(of: self)! + 1) % tabs.count]
  }

  var previous: PopupTab {
    let tabs = Self.allCases
    return tabs[(tabs.firstIndex(of: self)! + tabs.count - 1) % tabs.count]
  }
}
