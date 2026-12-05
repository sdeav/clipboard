import SwiftUI

// Places the preview panel on the right side of the content, inside the popup.
// The divider can be dragged to change the preview width, which is remembered.
struct PreviewSplitView<Content: View, Preview: View>: View {
  @Bindable var controller: PreviewController

  @ViewBuilder var content: () -> Content
  @ViewBuilder var preview: () -> Preview

  @Environment(\.uiMetrics) private var metrics
  @State private var dragStartWidth: CGFloat?

  var body: some View {
    GeometryReader { geometry in
      let previewWidth = controller.effectiveWidth(totalWidth: geometry.size.width, metrics: metrics)

      HStack(spacing: 0) {
        content()
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        if controller.isVisible {
          resizeDivider(totalWidth: geometry.size.width, currentWidth: previewWidth)

          preview()
            .frame(width: previewWidth)
            .frame(maxHeight: .infinity, alignment: .top)
        }
      }
      .frame(width: geometry.size.width, height: geometry.size.height)
    }
  }

  private func resizeDivider(totalWidth: CGFloat, currentWidth: CGFloat) -> some View {
    Divider()
      .padding(.vertical, metrics.verticalPadding)
      .frame(width: metrics.horizontalPadding)
      // macOS 26 broke gestures if no background is present.
      // The slight opacity white background is a workaround
      .background(Color.white.opacity(0.001))
      .excludeFromWindowMovableByBackground()
      .onHover { inside in
        if inside {
          if #available(macOS 15.0, *) {
            NSCursor.columnResize.push()
          } else {
            NSCursor.resizeLeftRight.push()
          }
        } else {
          NSCursor.pop()
        }
      }
      .gesture(
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
          .onChanged { value in
            let startWidth = dragStartWidth ?? currentWidth
            dragStartWidth = startWidth
            controller.width = PreviewController.clampedWidth(
              startWidth - value.translation.width,
              totalWidth: totalWidth,
              minimumListWidth: metrics.minimumListWidth,
              minimumPreviewWidth: metrics.minimumPreviewWidth
            )
          }
          .onEnded { _ in
            dragStartWidth = nil
          }
      )
      .accessibilityHidden(true)
  }
}
