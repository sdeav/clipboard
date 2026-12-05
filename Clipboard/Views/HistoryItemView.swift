import Defaults
import SwiftUI

private struct ThumbnailRequest: Equatable {
  var isPopupOpen: Bool
  var fileName: String?
}

struct HistoryItemView: View {
  @Bindable var item: HistoryItemDecorator
  var previous: HistoryItemDecorator?
  var next: HistoryItemDecorator?
  var index: Int

  private var selectionAppearance: SelectionAppearance {
    let previousSelected = previous?.isSelected ?? false
    let nextSelected = next?.isSelected ?? false
    switch (previousSelected, nextSelected) {
    case (true, false):
      return .topConnection
    case (false, true):
      return .bottomConnection
    case (true, true):
      return .topBottomConnection
    default:
      return .none
    }
  }

  @Default(.showHexColorSwatch) private var showHexColorSwatch
  @Environment(AppState.self) private var appState

  private var symbolName: String? {
    if let snippet = item.snippet {
      return snippet.isCode ? "chevron.left.forwardslash.chevron.right" : "doc.plaintext"
    }
    // Placeholder for images whose thumbnail isn't made yet or couldn't be made.
    if item.hasImage, item.thumbnailImage == nil {
      return "photo"
    }

    return nil
  }

  private var colorSwatchImage: NSImage? {
    guard showHexColorSwatch, !item.isSnippet else { return nil }
    return ColorImage.from(item.title)
  }

  private func performSelect() {
    if NSEvent.modifierFlags.contains(.command) && appState.multiSelectionEnabled {
      appState.navigator.addToSelection(item: item)
    } else {
      let flags = NSEvent.ModifierFlags.currentModifierFlags
      Task {
        appState.history.select(item, flags: flags)
      }
    }
  }

  var body: some View {
    ListItemView(
      id: item.id,
      selectionId: item.id,
      appIcon: item.isSnippet ? nil : item.applicationImage,
      image: item.thumbnailImage,
      accessoryImage: item.thumbnailImage != nil ? nil : colorSwatchImage,
      symbolName: symbolName,
      attributedTitle: item.attributedTitle,
      subtitle: item.subtitle,
      shortcuts: item.shortcuts,
      isSelected: item.isSelected,
      selectionIndex: item.multiSelectionIndex,
      selectionAppearance: selectionAppearance,
      accessibilityLabel: item.accessibilityLabel
    ) {
      Text(verbatim: item.title)
    }
    .accessibilityIdentifier("copy-history-item")
    .buttonAction(performSelect)
    .onAppear {
      // The list of the closed popup still updates; it must not load what closing released.
      guard !appState.popup.isClosed() else { return }

      appState.history.loadMoreIfNeeded(after: item)
    }
    // Rather than on appearing, which rows added while the popup was closed, e.g. a new
    // screenshot, did before it opened: the thumbnail is loaded once the popup is open and again
    // once the thumbnail file is made.
    .task(id: ThumbnailRequest(isPopupOpen: appState.history.isPopupOpen, fileName: item.item.thumbnailFileName)) {
      guard appState.history.isPopupOpen else { return }

      item.ensureThumbnailImage()
    }
    .accessibilityActions {
      if !item.isSnippet {
        Button {
          appState.history.togglePin(item)
        } label: {
          Text(item.isPinned ? "history_item_unpin_action" : "history_item_pin_action")
        }
        Button {
          appState.history.delete(item)
        } label: {
          Text("history_item_delete_action")
        }
      }
    }
  }
}
