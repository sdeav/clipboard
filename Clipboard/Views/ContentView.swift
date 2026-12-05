import Defaults
import SwiftUI

struct ContentView: View {
  @State private var appState = AppState.shared
  @State private var modifierFlags = ModifierFlags()
  @State private var scenePhase: ScenePhase = .background

  @Environment(\.colorScheme) private var colorScheme

  @Default(.uiScale) private var uiScale

  @FocusState private var searchFocused: Bool

  private var metrics: UIMetrics { UIMetrics(scale: uiScale) }

  // The history list and its right-hand preview fill the space below the search header and tabs.
  var body: some View {
    ZStack {
      if #available(macOS 26.0, *) {
        GlassEffectView()
      } else {
        VisualEffectView()
      }

      // Darkens the translucent background by about half in dark mode, keeping the blur.
      if colorScheme == .dark {
        Color.black.opacity(0.5)
      }

      KeyHandlingView(searchQuery: $appState.history.searchQuery, searchFocused: $searchFocused) {
        VStack(spacing: 0) {
          HeaderView(
            controller: appState.preview,
            searchFocused: $searchFocused
          )

          PopupTabsView()

          Divider()
            .opacity(appState.searchVisible ? 1 : 0)

          PreviewSplitView(controller: appState.preview) {
            VStack(alignment: .leading, spacing: 0) {
              HistoryListView(
                searchQuery: $appState.history.searchQuery,
                searchFocused: $searchFocused
              )
            }
            .animation(.default.speed(3), value: appState.history.items)
            .animation(
              .default.speed(3),
              value: appState.history.pasteStack?.id
            )
            .padding(.horizontal, metrics.horizontalPadding)
            .onAppear {
              searchFocused = true
            }
            .onMouseMove {
              appState.navigator.isKeyboardNavigating = false
            }
          } preview: {
            PreviewPanelView()
          }
          .frame(minHeight: 0, maxHeight: .infinity)
          .layoutPriority(1)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      // Rebuild the popup when the scale changes so that every size is recomputed.
      .id(uiScale)
      .task {
        guard !appState.history.isLoaded else { return }

        try? await appState.history.load()
      }
    }
    .environment(\.uiMetrics, metrics)
    .animation(.easeInOut(duration: 0.2), value: appState.searchVisible)
    .environment(appState)
    .environment(modifierFlags)
    .environment(\.scenePhase, scenePhase)
    .sheet(item: $appState.pasteEditorItem, onDismiss: { appState.isEditingItem = false }) { item in
      PasteEditorView(item: item) { text in
        appState.pasteEdited(text)
      }
      .environment(\.uiMetrics, metrics)
    }
    .sheet(item: $appState.snippetEditorRequest, onDismiss: { appState.isEditingItem = false }) { request in
      SnippetEditorView(snippet: request.snippet, draft: request.draft)
    }
    .onChange(of: appState.isEditingItem) { _, isEditingItem in
      // A sheet's text controls otherwise remain the logical focus target after
      // dismissal, preventing the popup's key handler from receiving shortcuts.
      searchFocused = !isEditingItem
    }
    // FloatingPanel is not a scene, so let's implement custom scenePhase..
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      guard !appState.isEditingItem else { return }

      if let window = $0.object as? NSWindow,
         let bundleIdentifier = Bundle.main.bundleIdentifier,
         window.identifier == NSUserInterfaceItemIdentifier(bundleIdentifier) {
        scenePhase = .active
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) {
      guard !appState.isEditingItem else { return }

      if let window = $0.object as? NSWindow,
         let bundleIdentifier = Bundle.main.bundleIdentifier,
         window.identifier == NSUserInterfaceItemIdentifier(bundleIdentifier) {
        scenePhase = .background
      }
    }
  }
}

#Preview {
  ContentView()
    .environment(\.locale, .init(identifier: "en"))
}
