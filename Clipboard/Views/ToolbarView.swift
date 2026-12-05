import Defaults
import KeyboardShortcuts
import SwiftUI

private struct KeyboardShortcutHelpModifier: ViewModifier {
  // A nil name produces help text without a keyboard shortcut substitution.
  let name: KeyboardShortcuts.Name?
  let key: String
  let tableName: String
  let comment: String = ""
  let replacementKey: String

  // Use the same localized description for visual help and the accessibility label.
  private var resolvedText: Text? {
    let localized = NSLocalizedString(key, tableName: tableName, comment: comment)
    guard let name else {
      return Text(localized)
    }
    guard let shortcut = KeyboardShortcuts.Shortcut(name: name) else {
      return nil
    }
    return Text(localized.replacingOccurrences(of: "{\(replacementKey)}", with: shortcut.description))
  }

  func body(content: Content) -> some View {
    if let resolvedText {
      content
        .help(resolvedText)
        .accessibilityLabel(resolvedText)
    } else {
      content
    }
  }
}

struct ToolbarButton<Label: View>: View {
  let action: @MainActor () -> Void
  let label: () -> Label

  @Environment(\.uiMetrics) private var metrics

  var body: some View {
    Button(action: action) {
      label()
        .font(.system(size: metrics.toolbarIconSize))
        .frame(minWidth: metrics.toolbarButtonSize, minHeight: metrics.toolbarButtonSize)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .frame(height: metrics.toolbarButtonSize)
    .excludeFromWindowMovableByBackground()
  }

  func shortcutKeyHelp(
    name: KeyboardShortcuts.Name? = nil,
    key: String,
    tableName: String,
    replacementKey: String = ""
  ) -> some View {
    self.modifier(
      KeyboardShortcutHelpModifier(
        name: name,
        key: key,
        tableName: tableName,
        replacementKey: replacementKey
      )
    )
  }

}

struct ToolbarView: View {
  @State private var appState = AppState.shared
  @State private var editingItem: HistoryItemDecorator?

  @Namespace var unionNamespace

  enum Section: Hashable {
    case itemOptions
  }

  private var shouldUnpin: Bool {
    return appState.navigator.selection.items.allSatisfy { $0.isPinned }
  }

  private var pinActionDisabled: Bool {
    return selectionContainsSnippet
      || appState.navigator.selection.items.contains { $0.isPinned }
      && appState.navigator.selection.items.contains { !$0.isPinned }
  }

  // Snippets can't be pinned or deleted from the popup, they are managed in Preferences.
  private var selectionContainsSnippet: Bool {
    appState.navigator.selection.items.contains { $0.isSnippet }
  }

  private var singleSelection: HistoryItemDecorator? {
    guard appState.navigator.selection.count == 1 else { return nil }
    return appState.navigator.selection.first
  }

  private var snippetSourceItem: HistoryItemDecorator? {
    guard let item = singleSelection, !item.isSnippet,
          item.hasPlainText || item.hasRichText, !item.hasImage, !item.hasFileURLs else { return nil }
    return item
  }

  private var editBeforePasteEnabled: Bool {
    singleSelection.flatMap(AppState.editableText(of:)) != nil
  }

  private var editItemEnabled: Bool {
    guard appState.navigator.selection.count == 1 else { return false }
    guard let item = appState.navigator.selection.first else { return false }
    return item.isSnippet || item.hasPlainText || item.hasRichText || item.hasImage
  }

  private var editableItem: HistoryItemDecorator? {
    guard editItemEnabled else { return nil }
    return appState.navigator.selection.first
  }

  var body: some View {
    HStack {
      if !appState.navigator.selection.isEmpty {
        Spacer()

        ToolbarButton {
          withAnimation {
            appState.togglePin()
          }
        } label: {
          if (appState.navigator.selection.items.allSatisfy { $0.isPinned }) {
            Image(systemName: "pin.slash.fill")
          } else {
            Image(systemName: "pin")
          }
        }
        .shortcutKeyHelp(
          name: .pin,
          key: shouldUnpin ? "UnpinKey" : "PinKey",
          tableName: "PreviewItemView",
          replacementKey: "pinKey"
        )
        .disabled(pinActionDisabled)

        ToolbarButton {
          appState.editBeforePaste()
        } label: {
          Image(systemName: "square.and.pencil")
        }
        .shortcutKeyHelp(key: "EditBeforePaste", tableName: "PreviewItemView")
        .disabled(!editBeforePasteEnabled)
        .accessibilityIdentifier("edit-before-paste")

        if let snippetSourceItem {
          ToolbarButton {
            appState.saveAsSnippet(snippetSourceItem)
          } label: {
            Image(systemName: "text.badge.plus")
          }
          .shortcutKeyHelp(key: "SaveAsSnippet", tableName: "PreviewItemView")
          .accessibilityIdentifier("save-as-snippet")
        }

        ToolbarButton {
          if let snippet = editableItem?.snippet {
            appState.editSnippet(snippet)
          } else {
            appState.isEditingItem = true
            editingItem = editableItem
          }
        } label: {
          Image(systemName: "pencil.and.list.clipboard")
        }
        .shortcutKeyHelp(key: "EditItem", tableName: "PreviewItemView")
        .disabled(!editItemEnabled)
        .accessibilityIdentifier("edit-item")

        ToolbarButton {
          appState.deleteSelection()
        } label: {
          Image(systemName: "trash")
        }
        .shortcutKeyHelp(
          name: .delete,
          key: "DeleteKey",
          tableName: "PreviewItemView",
          replacementKey: "deleteKey"
        )
        .disabled(selectionContainsSnippet)
      }

      if appState.navigator.pasteStackSelected {
        ToolbarButton {
          appState.removePasteStack()
        } label: {
          Image(systemName: "stop")
        }
        .accessibilityLabel(Text("toolbar_remove_paste_stack_action"))
      }
    }
    .sheet(item: $editingItem, onDismiss: {
      finishEditingPinnedItem()
    }) { item in
      ItemEditorView(for: item)
    }
  }

  private func finishEditingPinnedItem() {
    editingItem = nil
    appState.isEditingItem = false
  }
}
