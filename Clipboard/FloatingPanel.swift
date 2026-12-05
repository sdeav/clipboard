import Defaults
import SwiftUI

// An NSPanel subclass that implements floating panel traits.
// https://stackoverflow.com/questions/46023769/how-to-show-a-window-without-stealing-focus-on-macos
class FloatingPanel<Content: View>: NSPanel, NSWindowDelegate {
  var isPresented: Bool = false
  var statusBarButton: NSStatusBarButton?
  let onClose: () -> Void
  private let makeContent: () -> Content
  private var contentRemoval: DispatchWorkItem?

  // How long the views are kept once the popup closes, so that opening it again right away
  // doesn't make them again.
  static var contentRetention: TimeInterval { 10 }

  override var isMovable: Bool {
    get { Defaults[.popupPosition] != .statusItem }
    set {}
  }

  init(
    contentRect: NSRect,
    identifier: String = "",
    statusBarButton: NSStatusBarButton? = nil,
    onClose: @escaping () -> Void,
    view: @escaping () -> Content
  ) {
    self.onClose = onClose
    self.makeContent = view

    super.init(
        contentRect: contentRect,
        styleMask: [.nonactivatingPanel, .resizable, .closable, .fullSizeContentView],
        backing: .buffered,
        defer: false
    )

    self.statusBarButton = statusBarButton
    self.identifier = NSUserInterfaceItemIdentifier(identifier)

    delegate = self

    animationBehavior = .none
    isFloatingPanel = true
    // TODO: Automatically detect Chrome autofill that uses window layer 999 and set to screenSaver (1000). See #1403.
    level = .statusBar
    collectionBehavior = [.auxiliary, .stationary, .moveToActiveSpace, .fullScreenAuxiliary]
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    isMovableByWindowBackground = true
    hidesOnDeactivate = false
    backgroundColor = .clear
    titlebarSeparatorStyle = .none

    // Hide all traffic light buttons
    standardWindowButton(.closeButton)?.isHidden = true
    standardWindowButton(.miniaturizeButton)?.isHidden = true
    standardWindowButton(.zoomButton)?.isHidden = true

    applyRoundedCorners()
  }

  var hasContent: Bool { contentView is NSHostingView<FloatingPanelRootView<Content>> }

  // The views exist only while the popup is in use: they are made when it opens and released
  // `contentRetention` after it closes rather than kept hidden, which would keep the rows, the
  // preview with its decoded image, their layers and the window's backing store in memory
  // while the app idles.
  private func installContent() {
    contentRemoval?.cancel()
    contentRemoval = nil
    guard !hasContent else { return }

    contentView = NSHostingView(
      rootView: FloatingPanelRootView(
        content: makeContent(),
        onWindowDragEnded: { [weak self] in
          self?.saveWindowPosition()
        }
      )
    )
  }

  // Skipped when the popup opens again meanwhile.
  private func removeContentWhenClosed() {
    contentRemoval?.cancel()
    let removal = DispatchWorkItem { [weak self] in
      guard let self, !isPresented else { return }

      contentRemoval = nil
      removeContent()
    }
    contentRemoval = removal
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.contentRetention, execute: removal)
  }

  func removeContent() {
    guard !isPresented, hasContent else { return }

    contentView = NSView()
    applyRoundedCorners()
  }

  private func applyRoundedCorners() {
    let radius = Popup.cornerRadius + Popup.horizontalPadding

    for view in [contentView, contentView?.superview].compactMap({ $0 }) {
      view.wantsLayer = true
      view.layer?.cornerRadius = radius
      view.layer?.cornerCurve = .continuous
      view.layer?.masksToBounds = true
    }
  }

  func toggle(at popupPosition: PopupPosition = Defaults[.popupPosition]) {
    if isPresented {
      close()
    } else {
      open(at: popupPosition)
    }
  }

  func open(at popupPosition: PopupPosition = Defaults[.popupPosition]) {
    prepareToOpen(at: popupPosition)
    orderFrontRegardless()
    makeKey()
    isPresented = true

    if popupPosition == .statusItem {
      DispatchQueue.main.async {
        self.statusBarButton?.isHighlighted = true
      }
    }
  }

  // Makes the views when they were released, at the popup's size and position. They are laid
  // out before the panel becomes key, so that views made just now see it become active.
  func prepareToOpen(at popupPosition: PopupPosition = Defaults[.popupPosition]) {
    AppState.shared.history.popupWillOpen()
    let screenFrame = popupPosition.screen(statusBarButton: statusBarButton)?.visibleFrame
    let size = PopupPosition.fitted(
      Defaults[.windowSize],
      minimum: UIMetrics.current.minimumWindowSize,
      in: screenFrame
    )
    installContent()
    applyRoundedCorners()
    setContentSize(size)
    setFrameOrigin(popupPosition.origin(size: frame.size, statusBarButton: statusBarButton))
    contentView?.layoutSubtreeIfNeeded()
  }

  func saveWindowPosition() {
    if let screenFrame = screen?.visibleFrame {
      let anchorX = frame.minX + frame.width / 2 - screenFrame.minX
      let anchorY = frame.maxY - screenFrame.minY
      Defaults[.windowPosition] = NSPoint(x: anchorX / screenFrame.width, y: anchorY / screenFrame.height)
    }
  }

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    let minimumSize = UIMetrics.current.minimumWindowSize
    return NSSize(
      width: max(frameSize.width, minimumSize.width),
      height: max(frameSize.height, minimumSize.height)
    )
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    Defaults[.windowSize] = frame.size
    saveWindowPosition()
  }

  // Close automatically when out of focus, e.g. outside click.
  override func resignKey() {
    super.resignKey()
    // Don't hide while a modal interaction from this panel is active.
    if NSApp.alertWindow == nil && !AppState.shared.suppressPopupAutoClose {
      close()
    }
  }

  override func close() {
    super.close()
    let appState = AppState.shared
    appState.isEditingItem = false
    appState.navigator.isDragAndDropInProgress = false
    appState.navigator.isManualMultiSelect = false
    isPresented = false
    statusBarButton?.isHighlighted = false
    onClose()
    removeContentWhenClosed()
  }

  // Allow text inputs inside the panel can receive focus
  override var canBecomeKey: Bool {
    return true
  }
}

private struct FloatingPanelRootView<Content: View>: View {
  @State private var appState = AppState.shared

  let content: Content
  let onWindowDragEnded: () -> Void

  var body: some View {
    content
      // The safe area is ignored because the title bar still interferes with the geometry
      .ignoresSafeArea()
      .gesture(
        DragGesture()
          .onEnded { _ in
            onWindowDragEnded()
          }
      )
  }
}
