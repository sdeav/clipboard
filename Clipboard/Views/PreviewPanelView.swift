import SwiftUI

struct PreviewPanelView: View {
  @Environment(AppState.self) var appState
  @Environment(\.uiMetrics) private var metrics

  var body: some View {
    VStack(alignment: .leading, spacing: metrics.verticalPadding) {
      ToolbarView()

      if let item = appState.navigator.leadHistoryItem {
        PreviewItemView(item: item)
      } else if let pasteStack = appState.history.pasteStack,
        appState.navigator.pasteStackSelected {
        PasteStackPreviewView(pasteStack: pasteStack)
      } else {
        Spacer()
      }
    }
    .padding(.horizontal, metrics.rowHorizontalPadding)
    .padding(.vertical, metrics.verticalPadding)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}
