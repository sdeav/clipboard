import AppKit
import KeyboardShortcuts
import SwiftUI

struct PreviewItemView: View {
  private static let largeTextThreshold = 1_000

  var item: HistoryItemDecorator

  @Environment(\.uiMetrics) private var metrics
  // Space for an image: the width of the panel and, at most, its height.
  @State private var imageBounds: NSSize?

  private var textStyle: PreviewTextStyle {
    if let snippet = item.snippet {
      return snippet.isCode ? .code : .prose
    }
    return PreviewTextStyle.detect(item.previewText.string)
  }

  // Exact to the second, e.g. "Dec 4, 2026 at 9:41:07 AM".
  static func exactTimestamp(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .standard)
  }

  private var textFont: NSFont {
    switch textStyle {
    case .code:
      return .monospacedSystemFont(ofSize: metrics.codeFontSize, weight: .regular)
    case .prose:
      return .systemFont(ofSize: metrics.previewFontSize)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if item.hasImage {
        PreviewImageView(item: item, bounds: imageBounds)
          .id(item.id)
      } else {
        if item.previewText.byteCount >= Self.largeTextThreshold {
          LargeTextView(text: item.previewText.string, font: textFont)
            .id("textpreview-\(item.id)")
        } else {
          ScrollView([.vertical]) {
            Text(item.previewText.string)
              .font(Font(textFont))
              .lineSpacing(metrics.scaled(2))
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxWidth: .infinity)
        }
      }

      Spacer(minLength: 0)

      Divider()
        .padding(.vertical, metrics.verticalPadding)

      if let snippet = item.snippet {
        snippetMetadata(snippet)
      } else {
        historyMetadata
      }
    }
    .font(metrics.secondaryFont)
    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
      imageBounds = size.width > 0 && size.height > 0 ? size : nil
    }
  }

  @ViewBuilder
  private func snippetMetadata(_ snippet: Snippet) -> some View {
    HStack(spacing: 3) {
      Image(systemName: snippet.isCode ? "chevron.left.forwardslash.chevron.right" : "doc.plaintext")
        .foregroundStyle(Color.accentColor)
      Text(snippet.isCode ? "SnippetCode" : "SnippetText", tableName: "PreviewItemView")
    }

    metadataRow("SnippetCreated", Self.exactTimestamp(snippet.createdAt))
    metadataRow("SnippetModified", Self.exactTimestamp(snippet.updatedAt))
    if let lastUsedAt = snippet.lastUsedAt {
      metadataRow("SnippetLastUsed", Self.exactTimestamp(lastUsedAt))
    }
  }

  private func metadataRow(_ key: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 3) {
      Text(LocalizedStringKey(key), tableName: "PreviewItemView")
      Text(value)
        .textSelection(.enabled)
    }
  }

  @ViewBuilder
  private var historyMetadata: some View {
    HStack(spacing: 3) {
      Text("Application", tableName: "PreviewItemView")
      if let application = item.application {
        AppImageView(
          appImage: item.applicationImage,
          size: NSSize(width: metrics.smallIconSize, height: metrics.smallIconSize)
        )
        Text(application)
      } else {
        Text("UnknownApplication", tableName: "PreviewItemView")
          .foregroundStyle(.secondary)
      }
    }

    if item.hasImage, let dimensions = item.imageDimensions {
      HStack(spacing: 3) {
        Text("Dimensions", tableName: "PreviewItemView")
        Text(dimensions)
      }
    }

    if item.hasImage, let size = item.imageSize {
      HStack(spacing: 3) {
        Text("Size", tableName: "PreviewItemView")
        Text(size)
      }
    }

    metadataRow("FirstCopyTime", Self.exactTimestamp(item.item.firstCopiedAt))
    metadataRow("LastCopyTime", Self.exactTimestamp(item.item.lastCopiedAt))
    metadataRow("NumberOfCopies", String(item.item.numberOfCopies))
  }
}

// What the preview of an image is requested again for: the panel growing past the decoded
// size, the popup opening and the preview being dropped while displayed, e.g. when the popup
// closed and opened again before its views were released.
struct PreviewImageRequest: Equatable {
  var pixels: Int?
  var isPopupOpen: Bool
  var revision: Int
}

// The preview of an image, decoded at the size of `bounds` once the panel is laid out, and
// requested again as `PreviewImageRequest` describes.
private struct PreviewImageView: View {
  var item: HistoryItemDecorator
  var bounds: NSSize?

  @Environment(AppState.self) private var appState
  @Environment(\.uiMetrics) private var metrics
  @State private var isFailed = false

  private var pixels: Int? {
    bounds.map {
      PreviewImageLoader.pixels(for: item.imageMetadata, fitting: $0, scale: HistoryItemDecorator.displayScale)
    }
  }

  var body: some View {
    Group {
      if let image = item.previewImage {
        previewImage {
          Image(nsImage: image)
            .resizable()
        }
      } else {
        previewImage {
          ZStack {
            Color.gray.opacity(0.3)
              .frame(
                idealWidth: HistoryItemDecorator.previewImageSize.width,
                idealHeight: HistoryItemDecorator.previewImageSize.height
              )
            if isFailed {
              Image(systemName: "photo.badge.exclamationmark")
                .symbolRenderingMode(.multicolor)
                .frame(alignment: .center)
            } else {
              ProgressView()
                .frame(alignment: .center)
            }
          }
        }
      }
    }
    .task(id: PreviewImageRequest(
      pixels: pixels,
      isPopupOpen: appState.history.isPopupOpen,
      revision: PreviewImageLoader.shared.revision
    )) {
      // Closing the popup released the preview; it is loaded again once the popup opens.
      guard let bounds, appState.history.isPopupOpen else { return }

      isFailed = false
      let image = await item.asyncGetPreviewImage(fitting: bounds)
      // A request replaced by another one of this view leaves it to that one. Any other request
      // that ends without an image, e.g. cancelled by another caller, shows the failure rather
      // than leave the progress indicator up.
      if !Task.isCancelled {
        isFailed = image == nil && item.previewImage == nil
      }
    }
  }

  @ViewBuilder
  private func previewImage(content: () -> some View) -> some View {
    content()
      .aspectRatio(contentMode: .fit)
      .clipShape(.rect(cornerRadius: metrics.cornerRadius))
      .frame(maxWidth: .infinity, alignment: .center)
  }
}
