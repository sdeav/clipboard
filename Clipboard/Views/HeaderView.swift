import Defaults
import SwiftUI

struct HeaderView: View {
  @State private var appState = AppState.shared
  @Environment(\.uiMetrics) private var metrics

  let controller: PreviewController
  @FocusState.Binding var searchFocused: Bool

  var body: some View {
    HStack(alignment: .center, spacing: metrics.horizontalPadding) {
      ListHeaderView(
        searchFocused: $searchFocused,
        searchQuery: $appState.history.searchQuery
      )

      ToolbarButton {
        controller.toggle()
      } label: {
        Image(systemName: "sidebar.right")
          .foregroundStyle(controller.isVisible ? .primary : .secondary)
      }
      .shortcutKeyHelp(
        name: .togglePreview,
        key: controller.isVisible ? "ClosePreview" : "OpenPreview",
        tableName: "PreviewItemView",
        replacementKey: "previewKey"
      )
    }
    .opacity(appState.searchVisible ? 1 : 0)
    .accessibilityHidden(!appState.searchVisible)
    .padding(.horizontal, metrics.rowHorizontalPadding)
    .padding(.vertical, appState.searchVisible ? metrics.verticalPadding : 0)
    .frame(maxHeight: !appState.searchVisible ? 0 : nil, alignment: .top)
    .clipped()
  }
}
