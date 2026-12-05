import AppKit
import Defaults

nonisolated struct StorageType: Sendable {
  static let files = StorageType(types: [.fileURL])
  static let images = StorageType(types: [.png, .tiff, .jpeg, .heic])
  static let text = StorageType(types: [.html, .rtf, .string])
  static let all = StorageType(types: files.types + images.types + text.types)

  var types: [NSPasteboard.PasteboardType]
}

nonisolated let finderBundleIdentifier = "com.apple.finder"

nonisolated extension Defaults.Keys {
#if DEBUG
  // UI Tests bundle preferences
  static let testingSuiteName = "\(Bundle.main.bundleIdentifier ?? "com.sdeav.Clipboard").uitests"

  // When UI tests run with the `enable-testing` argument, window and pin
  // preferences are stored in a separate xcuitest bundle
  nonisolated(unsafe) private static let preferencesSuite: UserDefaults = {
    if History.isRunningUnitTests {
      return UserDefaults(suiteName: "\(testingSuiteName).\(UUID())")!
    }
    if AppDelegate.isTesting {
      return UserDefaults(suiteName: testingSuiteName) ?? .standard
    }
    return .standard
  }()
#else
  nonisolated(unsafe) private static let preferencesSuite: UserDefaults = .standard
#endif

  static let binaryPayloadLimit = Key<BinaryPayloadLimit>(
    "binaryPayloadLimit", default: .fiveMB, suite: preferencesSuite
  )
  static let clearOnQuit = Key<Bool>("clearOnQuit", default: false, suite: preferencesSuite)
  static let clearSystemClipboard = Key<Bool>("clearSystemClipboard", default: false, suite: preferencesSuite)
  static let clipboardCheckInterval = Key<Double>("clipboardCheckInterval", default: 0.5, suite: preferencesSuite)
  static let enabledPasteboardTypes = Key<Set<NSPasteboard.PasteboardType>>(
    "enabledPasteboardTypes", default: Set(StorageType.all.types), suite: preferencesSuite
  )
  static let highlightMatch = Key<HighlightMatch>("highlightMatch", default: .bold, suite: preferencesSuite)
  static let ignoreAllAppsExceptListed = Key<Bool>("ignoreAllAppsExceptListed", default: false, suite: preferencesSuite)
  static let ignoreEvents = Key<Bool>("ignoreEvents", default: false, suite: preferencesSuite)
  static let ignoreOnlyNextEvent = Key<Bool>("ignoreOnlyNextEvent", default: false, suite: preferencesSuite)
  static let ignoreRegexp = Key<[String]>("ignoreRegexp", default: [], suite: preferencesSuite)
  static let ignoredApps = Key<[String]>("ignoredApps", default: [finderBundleIdentifier], suite: preferencesSuite)
  static let ignoredPasteboardTypes = Key<Set<String>>(
    "ignoredPasteboardTypes",
    default: Set([
      "Pasteboard generator type",
      "com.agilebits.onepassword",
      "com.typeit4me.clipping",
      "de.petermaurer.TransientPasteboardType",
      "net.antelle.keeweb"
    ]),
    suite: preferencesSuite
  )
  static let historyExpiration = Key<HistoryExpiration>("historyExpiration", default: .never, suite: preferencesSuite)
  // Number of unpinned items to keep, `HistoryLimit.unlimited` (0) keeps everything.
  static let historyLimit = Key<Int>("historyLimit", default: HistoryLimit.unlimited, suite: preferencesSuite)
  static let imageMaxHeight = Key<Int>("imageMaxHeight", default: 40, suite: preferencesSuite)
  static let menuIcon = Key<MenuIcon>("menuIcon", default: .logo, suite: preferencesSuite)
  static let migrations = Key<[String: Bool]>("migrations", default: [:], suite: preferencesSuite)
  static let pasteByDefault = Key<Bool>("pasteByDefault", default: false, suite: preferencesSuite)
  static let pinOrder = Key<PinOrder>("pinOrder", default: PinOrder(), suite: preferencesSuite)
  static let pinTo = Key<PinsPosition>("pinTo", default: .top, suite: preferencesSuite)
  static let popupPosition = Key<PopupPosition>("popupPosition", default: .screen, suite: preferencesSuite)
  // Distance from the top of the visible screen area to the top of the popup, as a fraction of its height.
  static let popupVerticalPosition = Key<Double>("popupVerticalPosition", default: 0.25, suite: preferencesSuite)
  static let popupScreen = Key<Int>("popupScreen", default: 0, suite: preferencesSuite)
  static let removeFormattingByDefault = Key<Bool>("removeFormattingByDefault", default: false, suite: preferencesSuite)
  static let searchMode = Key<Search.Mode>("searchMode", default: .exact, suite: preferencesSuite)
  static let showInStatusBar = Key<Bool>("showInStatusBar", default: true, suite: preferencesSuite)
  static let showRecentCopyInMenuBar = Key<Bool>("showRecentCopyInMenuBar", default: false, suite: preferencesSuite)
  static let showSearch = Key<Bool>("showSearch", default: true, suite: preferencesSuite)
  static let searchVisibility = Key<SearchVisibility>("searchVisibility", default: .always, suite: preferencesSuite)
  static let showSpecialSymbols = Key<Bool>("showSpecialSymbols", default: true, suite: preferencesSuite)
  static let showTitle = Key<Bool>("showTitle", default: true, suite: preferencesSuite)
  // Limited to 999 items before `historyLimit` replaced it. Only read by the migration.
  static let legacyHistorySize = Key<Int?>("historySize", default: nil, suite: preferencesSuite)
  static let sortBy = Key<Sorter.By>("sortBy", default: .lastCopiedAt, suite: preferencesSuite)
  // Clearing the history now always asks for confirmation. Only read by the migration.
  static let legacySuppressClearAlert = Key<Bool?>("suppressClearAlert", default: nil, suite: preferencesSuite)
  // Text recognition in images is gone. Only cleared by the migration.
  static let legacyRecognizeTextInImages = Key<Bool?>("recognizeTextInImages", default: nil, suite: preferencesSuite)
  static let windowSize = Key<NSSize>("windowSize", default: UIMetrics.defaultWindowSize, suite: preferencesSuite)
  static let windowPosition = Key<NSPoint>("windowPosition", default: NSPoint(x: 0.5, y: 0.8), suite: preferencesSuite)
  static let showApplicationIcons = Key<Bool>("showApplicationIcons", default: false, suite: preferencesSuite)
  static let showHexColorSwatch = Key<Bool>("showHexColorSwatch", default: true, suite: preferencesSuite)
  static let previewWidth = Key<CGFloat>("previewWidth", default: 380, suite: preferencesSuite)
  static let showPreviewPanel = Key<Bool>("showPreviewPanel", default: true, suite: preferencesSuite)
  static let uiScale = Key<Double>("uiScale", default: 1.0, suite: preferencesSuite)
}
