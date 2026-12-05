import AppKit
import Defaults
import Foundation
import Settings
import SwiftUI

@Observable
class AppState: Sendable {
  static let shared = AppState(history: History.shared)

  let multiSelectionEnabled = false

  var appDelegate: AppDelegate?
  var popup: Popup
  var history: History
  var navigator: NavigationManager
  var preview: PreviewController

  var isEditingItem: Bool = false
  // Item whose text is edited before it is pasted.
  var pasteEditorItem: HistoryItemDecorator?
  var snippetEditorRequest: SnippetEditorRequest?

  struct SnippetEditorRequest: Identifiable {
    let id = UUID()
    // Nil when a new snippet is created.
    var snippet: Snippet?
    var draft: Snippets.Draft
  }
  var suppressPopupAutoClose: Bool {
    return navigator.isDragAndDropInProgress || isEditingItem
  }

  var searchVisible: Bool {
    if !Defaults[.showSearch] { return false }
    switch Defaults[.searchVisibility] {
    case .always: return true
    case .duringSearch: return !history.searchQuery.isEmpty
    }
  }

  var menuIconText: String {
    var title = history.latestItem?.text.shortened(to: 100)
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    title.unicodeScalars.removeAll(where: CharacterSet.newlines.contains)
    return title.shortened(to: 20)
  }

  private let about = About()
  // Appearance and Snippets each have 650 points of content and 30 points of padding on each side.
  private static let preferencesPaneBaselineWidth: CGFloat = 710
  private var settingsWindowController: SettingsWindowController?
  private var settingsQuitMonitor: Any?
  private var settingsCloseObserver: NSObjectProtocol?

  init(history: History) {
    self.history = history
    popup = Popup()
    navigator = NavigationManager(history: history)
    preview = PreviewController()
  }

  @MainActor
  func select(flags modifierFlags: NSEvent.ModifierFlags) {
    if !navigator.selection.isEmpty {
      if navigator.isMultiSelectInProgress {
        navigator.isManualMultiSelect = false
        history.startPasteStack(selection: &navigator.selection, flags: modifierFlags)
      } else {
        history.select(navigator.selection.first, flags: modifierFlags)
      }
    } else {
      Clipboard.shared.copyFromApp(history.searchQuery)
      history.searchQuery = ""
    }
  }

  @MainActor
  func selectTab(_ tab: PopupTab) {
    history.select(tab: tab)
    if history.searchQuery.isEmpty {
      navigator.select(item: history.firstListItem ?? history.firstPinnedItem)
    } else {
      navigator.highlightFirst()
    }
  }

  // Text of the item that can be edited before pasting, nil for images and files.
  @MainActor
  static func editableText(of item: HistoryItemDecorator) -> String? {
    if let snippet = item.snippet {
      return snippet.content
    }
    guard !item.hasImage, !item.hasFileURLs else { return nil }

    return item.item.text ?? (item.hasRichText ? item.item.previewableText : nil)
  }

  @MainActor
  func editBeforePaste() {
    guard navigator.selection.count == 1,
          let item = navigator.leadHistoryItem,
          Self.editableText(of: item) != nil else { return }

    isEditingItem = true
    pasteEditorItem = item
  }

  // Pastes edited text like a selected item. The edited text is a new copy, so it is
  // added to the history while the original item stays unchanged.
  @MainActor
  func pasteEdited(_ text: String) {
    pasteEditorItem = nil
    isEditingItem = false
    popup.close()
    Clipboard.shared.copyFromApp(text)
    Clipboard.shared.paste()
    Task {
      history.searchQuery = ""
    }
  }

  @MainActor
  func saveAsSnippet(_ item: HistoryItemDecorator) {
    guard !item.isSnippet else { return }

    isEditingItem = true
    snippetEditorRequest = SnippetEditorRequest(draft: Snippets.draft(from: item.item))
  }

  @MainActor
  func editSnippet(_ snippet: Snippet) {
    isEditingItem = true
    snippetEditorRequest = SnippetEditorRequest(
      snippet: snippet,
      draft: Snippets.Draft(name: snippet.name, content: snippet.content, isCode: snippet.isCode)
    )
  }

  @MainActor
  func togglePin() {
    withTransaction(Transaction()) {
      navigator.selection.forEach { _, item in
        history.togglePin(item)
      }
    }
  }

  @MainActor
  func removePasteStack() {
    history.interruptPasteStack()
    navigator.highlightFirst()
  }

  @MainActor
  func deleteSelection() {
    guard let leadItem = navigator.leadHistoryItem else { return }
    let nextUnselectedItem = history.nearestVisible(to: leadItem) { !$0.isSelected }

    withTransaction(Transaction()) {
      navigator.selection.forEach { _, item in
        history.delete(item)
      }
      navigator.select(item: nextUnselectedItem)
    }
  }

  func openAbout() {
    about.openAbout(nil)
  }

  @MainActor
  func openPreferences() { // swiftlint:disable:this function_body_length
    if settingsWindowController == nil {
      let generalTitle = NSLocalizedString("Title", tableName: "GeneralSettings", comment: "")
      let storageTitle = NSLocalizedString("Title", tableName: "StorageSettings", comment: "")
      let appearanceTitle = NSLocalizedString("Title", tableName: "AppearanceSettings", comment: "")
      let ignoreTitle = NSLocalizedString("Title", tableName: "IgnoreSettings", comment: "")
      let advancedTitle = NSLocalizedString("Title", tableName: "AdvancedSettings", comment: "")
      let snippetsTitle = NSLocalizedString("snippets_pane_title", comment: "")
      let toolbarTitles = [generalTitle, storageTitle, snippetsTitle, appearanceTitle, ignoreTitle, advancedTitle]
      let titleAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]
      let titleWidth = toolbarTitles.reduce(CGFloat.zero) {
        $0 + ($1 as NSString).size(withAttributes: titleAttributes).width
      }
      let toolbarItemSpacing: CGFloat = 24
      let toolbarEdgeSpacing: CGFloat = 40
      let toolbarWidth = titleWidth + CGFloat(toolbarTitles.count) * toolbarItemSpacing + toolbarEdgeSpacing
      let paneWidth = max(Self.preferencesPaneBaselineWidth, ceil(toolbarWidth))
      settingsWindowController = SettingsWindowController(
        panes: [
          Settings.Pane(
            identifier: Settings.PaneIdentifier.general,
            title: generalTitle,
            toolbarIcon: NSImage.gearshape!
          ) {
            GeneralSettingsPane()
              .frame(width: paneWidth)
          },
          Settings.Pane(
            identifier: Settings.PaneIdentifier.storage,
            title: storageTitle,
            toolbarIcon: NSImage.externaldrive!
          ) {
            StorageSettingsPane()
              .frame(width: paneWidth)
          },
          Settings.Pane(
            identifier: Settings.PaneIdentifier.snippets,
            title: snippetsTitle,
            toolbarIcon: NSImage.snippets!
          ) {
            SnippetsSettingsPane()
              .frame(width: paneWidth)
          },
          Settings.Pane(
            identifier: Settings.PaneIdentifier.appearance,
            title: appearanceTitle,
            toolbarIcon: NSImage.paintpalette!
          ) {
            AppearanceSettingsPane()
              .frame(width: paneWidth)
          },
          Settings.Pane(
            identifier: Settings.PaneIdentifier.ignore,
            title: ignoreTitle,
            toolbarIcon: NSImage.nosign!
          ) {
            IgnoreSettingsPane()
              .frame(width: paneWidth)
          },
          Settings.Pane(
            identifier: Settings.PaneIdentifier.advanced,
            title: advancedTitle,
            toolbarIcon: NSImage.gearshape2!
          ) {
            AdvancedSettingsPane()
              .frame(width: paneWidth)
          }
        ]
      )
    }
    settingsWindowController?.show()
    settingsWindowController?.window?.orderFrontRegardless()
    installSettingsQuitMonitor()
    observeSettingsClose()
  }

  // The window with all its panes is created again when Preferences is opened next, rather
  // than kept in memory while the app runs in the background.
  private func observeSettingsClose() {
    guard settingsCloseObserver == nil, let window = settingsWindowController?.window else { return }

    settingsCloseObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: window,
      queue: .main
    ) { [weak self] _ in
      // After the window has finished closing.
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self?.releaseSettingsWindow() }
      }
    }
  }

  private func releaseSettingsWindow() {
    guard settingsWindowController?.window?.isVisible != true else { return }

    if let settingsCloseObserver {
      NotificationCenter.default.removeObserver(settingsCloseObserver)
    }
    settingsCloseObserver = nil
    if let settingsQuitMonitor {
      NSEvent.removeMonitor(settingsQuitMonitor)
    }
    settingsQuitMonitor = nil
    settingsWindowController = nil
  }

  // The popup no longer offers Quit, so ⌘Q quits while Preferences is the key window.
  // The app has no visible main menu (LSUIElement), so this can't rely on menu key equivalents.
  private func installSettingsQuitMonitor() {
    guard settingsQuitMonitor == nil else { return }

    settingsQuitMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self,
            let settingsWindow = settingsWindowController?.window,
            event.window === settingsWindow,
            KeyChord(event) == .quit else {
        return event
      }

      quit()
      return nil
    }
  }

  func quit() {
    NSApp.terminate(self)
  }
}
