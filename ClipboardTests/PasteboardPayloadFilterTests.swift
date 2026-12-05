import AppKit
import Testing
@testable import Clipboard

@MainActor
struct PasteboardPayloadFilterTests {
  private let limit = 5_000_000

  @Test("Text and URLs are kept regardless of size")
  func textAndURLsAreExempt() {
    let types: [NSPasteboard.PasteboardType] = [
      .string, .html, .rtf, .fileURL, .init("public.url"), .init("public.text")
    ]
    let result = PasteboardPayloadFilter.filter(
      types.map { (type: $0, size: limit + 1) }, limit: limit, isUniversalClipboard: false
    )

    #expect(result.keptTypes == Set(types))
    #expect(!result.didDrop)
  }

  @Test("Images without a file reference are kept regardless of size")
  func standaloneImagesAreExempt() {
    let result = PasteboardPayloadFilter.filter(
      [(.png, limit + 1), (.tiff, limit + 1)], limit: limit, isUniversalClipboard: false
    )

    #expect(result.keptTypes == [.png, .tiff])
    #expect(!result.didDrop)
  }

  @Test("Binary representations honor the inclusive size limit", arguments: ["com.adobe.pdf", "com.example.private"])
  func binaryPayloadsUseInclusiveLimit(identifier: String) {
    let type = NSPasteboard.PasteboardType(identifier)
    let atLimit = PasteboardPayloadFilter.filter([(type, limit)], limit: limit, isUniversalClipboard: false)
    let overLimit = PasteboardPayloadFilter.filter([(type, limit + 1)], limit: limit, isUniversalClipboard: false)

    #expect(atLimit.keptTypes == [type])
    #expect(!atLimit.didDrop)
    #expect(overLimit.keptTypes.isEmpty)
    #expect(overLimit.didDrop)
  }

  @Test("An unlimited size keeps all representations without a file reference")
  func unlimitedSizeKeepsAllRepresentations() {
    let types: [NSPasteboard.PasteboardType] = [.pdf, .init("com.example.private"), .png, .string]
    let result = PasteboardPayloadFilter.filter(
      types.map { (type: $0, size: limit + 1) }, limit: nil, isUniversalClipboard: false
    )

    #expect(result.keptTypes == Set(types))
    #expect(!result.didDrop)
  }

  @Test("Local file copies discard binary data and cap image representations")
  func localFilesRestrictBinaryDataAndImages() {
    let result = PasteboardPayloadFilter.filter(
      [(.fileURL, 100), (.string, limit + 1), (.pdf, 10), (.png, limit + 1), (.tiff, limit)],
      limit: limit,
      isUniversalClipboard: false
    )

    #expect(result.keptTypes == [.fileURL, .string, .tiff])
    #expect(result.didDrop)
  }

  @Test("Local file copies discard binary data with an unlimited size")
  func localFilesStillDiscardBinaryDataWithUnlimitedSize() {
    let result = PasteboardPayloadFilter.filter(
      [(.fileURL, 100), (.pdf, 10), (.png, limit + 1)], limit: nil, isUniversalClipboard: false
    )

    #expect(result.keptTypes == [.fileURL, .png])
    #expect(result.didDrop)
  }

  @Test("Universal Clipboard keeps a large JPEG alongside a file reference")
  func universalClipboardKeepsLargeImage() {
    let result = PasteboardPayloadFilter.filter(
      [(.fileURL, 100), (.jpeg, limit + 1), (.pdf, limit)], limit: limit, isUniversalClipboard: true
    )

    #expect(result.keptTypes == [.fileURL, .jpeg, .pdf])
    #expect(!result.didDrop)
  }

  @Test("Metadata and markers are kept even on local file copies")
  func metadataIsExempt() {
    let types: [NSPasteboard.PasteboardType] = [
      .fileURL, .source, .fromApp, .modified, .universalClipboard, .linkPresentationMetadata,
      .customChromiumWebData, .customWebKitPasteboardData, .chromiumSourceUrl, .chromiumSourceToken, .notesRichText
    ]
    let result = PasteboardPayloadFilter.filter(
      types.map { (type: $0, size: limit + 1) }, limit: limit, isUniversalClipboard: false
    )

    #expect(result.keptTypes == Set(types))
    #expect(!result.didDrop)
  }
}
