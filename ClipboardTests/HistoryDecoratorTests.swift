import AppKit
import Testing
import Defaults
@testable import Clipboard

extension SharedStateTests {
  @MainActor
  final class HistoryItemDecoratorTests {
    let savedHighlightMatch = Defaults[.highlightMatch]
    let savedImageMaxHeight = Defaults[.imageMaxHeight]

    var firstCopiedAt: Date! {
      let formatter = DateFormatter()
      formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
      return formatter.date(from: "2020/07/10 12:31:34")
    }

    var lastCopiedAt: Date! {
      let formatter = DateFormatter()
      formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
      return formatter.date(from: "2020/07/10 12:41:34")
    }

    init() {
      Defaults[.highlightMatch] = .bold
      Defaults[.imageMaxHeight] = 40
    }

    deinit {
      Defaults[.imageMaxHeight] = savedImageMaxHeight
      Defaults[.highlightMatch] = savedHighlightMatch
    }

    @Test("String")
    func string() {
      let title = "foo"
      let itemDecorator = historyItemDecorator(title)
      #expect(itemDecorator.title == title)
      #expect(itemDecorator.previewImage == nil)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("RTF")
    func rtf() {
      let rtf = NSAttributedString(string: "foo").rtf(
        from: NSRange(0...2),
        documentAttributes: [:]
      )
      let itemDecorator = historyItemDecorator(rtf, .rtf)
      #expect(itemDecorator.title == "foo")
      #expect(itemDecorator.previewImage == nil)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("HTML")
    func html() {
      let html = "<a href='#'>foo</a>".data(using: .utf8)
      let itemDecorator = historyItemDecorator(html, .html)
      #expect(itemDecorator.title == "foo")
      #expect(itemDecorator.previewImage == nil)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("Image")
    func image() async throws {
      let image = try #require(NSImage(named: "StatusBarMenuImage"))
      let itemDecorator = try imageDecorator(image)
      defer { try? Storage.shared.delete(itemDecorator.item) }

      #expect(itemDecorator.title.isEmpty)
      let preview = try #require(await itemDecorator.asyncGetPreviewImage())
      #expect(preview.size == image.size)
      let thumbnail = try await loadThumbnail(for: itemDecorator)
      #expect(thumbnail.size == image.size)
    }

    @Test("Image with height bigger than max height")
    func imageWithHeightBiggerThanMaxHeight() async throws {
      let image = try #require(NSImage(named: "NSApplicationIcon"))
      let itemDecorator = try imageDecorator(image)
      defer { try? Storage.shared.delete(itemDecorator.item) }

      let thumbnail = try await loadThumbnail(for: itemDecorator)
      #expect(thumbnail.size == NSSize(width: 40, height: 40))
    }

    @Test("File", arguments: ["/tmp/foo.bar", "/tmp/产品培训/产品培训.txt"])
    func file(path: String) {
      let url = URL(fileURLWithPath: path)
      let itemDecorator = historyItemDecorator(url)
      #expect(itemDecorator.title == "file://\(path)")
      #expect(itemDecorator.previewImage == nil)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("Item without data")
    func itemWithoutData() {
      let itemDecorator = historyItemDecorator(nil)
      #expect(itemDecorator.title == "")
      #expect(itemDecorator.previewImage == nil)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("Unpinned by default")
    func unpinnedByDefault() {
      let itemDecorator = historyItemDecorator("foo")
      #expect(itemDecorator.item.pin == nil)
      #expect(!itemDecorator.isPinned)
    }

    @Test("Deallocates when no longer referenced")
    func deallocatesWhenNoLongerReferenced() {
      weak var weakDecorator: HistoryItemDecorator?

      autoreleasepool {
        let itemDecorator = historyItemDecorator("foo")
        weakDecorator = itemDecorator
        #expect(weakDecorator != nil)
      }

      #expect(weakDecorator == nil)
    }

    @Test("Highlight")
    func highlight() throws {
      let itemDecorator = historyItemDecorator("foo bar baz")
      itemDecorator.highlight("random", [
        range(from: 1, to: 2, in: itemDecorator),
        range(from: 8, to: 10, in: itemDecorator)
      ])
      var expectedTitle = AttributedString("foo bar baz")
      expectedTitle[try #require(expectedTitle.range(of: "oo"))].inlinePresentationIntent = .stronglyEmphasized
      expectedTitle[try #require(expectedTitle.range(of: "baz"))].inlinePresentationIntent = .stronglyEmphasized
      #expect(itemDecorator.attributedTitle == expectedTitle)
      itemDecorator.highlight("", [])
      #expect(itemDecorator.attributedTitle == nil)
    }

    @Test("Highlight follows the UI scale")
    func highlightFollowsUIScale() throws {
      let savedScale = Defaults[.uiScale]
      let savedHighlightMatch = Defaults[.highlightMatch]
      defer {
        Defaults[.uiScale] = savedScale
        Defaults[.highlightMatch] = savedHighlightMatch
      }

      for highlightMatch in [HighlightMatch.bold, .italic] {
        Defaults[.highlightMatch] = highlightMatch
        Defaults[.uiScale] = 1
        let itemDecorator = historyItemDecorator("foo bar")
        itemDecorator.highlight("foo", [range(from: 0, to: 2, in: itemDecorator)])
        let highlighted = try #require(itemDecorator.attributedTitle)

        // The highlight carries no font of its own, so it is rendered with the row's
        // title font, which is derived from the current scale.
        Defaults[.uiScale] = 1.5
        #expect(highlighted.runs.allSatisfy { $0.font == nil })
        #expect(highlighted.runs.contains { $0.inlinePresentationIntent != nil })
      }
    }

    private func historyItemDecorator(
      _ value: String?,
      application: String? = "com.apple.finder"
    ) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.string.rawValue,
          value: value?.data(using: .utf8)
        )
      ]
      let item = HistoryItem(contents: contents)
      item.title = item.generateTitle()
      item.application = application
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt

      return HistoryItemDecorator(item)
    }

    private func historyItemDecorator(
      _ value: Data?,
      _ type: NSPasteboard.PasteboardType
    ) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: type.rawValue,
          value: value
        )
      ]
      let item = HistoryItem(contents: contents)
      item.title = item.generateTitle()
      item.application = "com.apple.finder"
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt
      item.numberOfCopies = 2

      return HistoryItemDecorator(item)
    }

    private func imageDecorator(_ image: NSImage) throws -> HistoryItemDecorator {
      let data = try #require(image.tiffRepresentation)
      let item = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.tiff.rawValue, value: data)
      ])
      try Storage.shared.insert(item)
      return HistoryItemDecorator(item)
    }

    private func loadThumbnail(for decorator: HistoryItemDecorator) async throws -> NSImage {
      ImageProcessor.shared.enqueue(decorator.item)
      await ImageProcessor.shared.waitUntilIdle()
      let fileName = try #require(decorator.item.thumbnailFileName)
      #expect(await ThumbnailCache.shared.load(
        fileName, fitting: HistoryItemDecorator.thumbnailImageSize, scale: HistoryItemDecorator.displayScale,
        originalSize: decorator.item.imageMetadata?.pointSize
      ))
      return try #require(decorator.thumbnailImage)
    }

    private func historyItemDecorator(_ value: URL) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.fileURL.rawValue,
          value: value.dataRepresentation
        ),
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.string.rawValue,
          value: value.lastPathComponent.data(using: .utf8)
        )
      ]
      let item = HistoryItem(contents: contents)
      item.title = item.generateTitle()
      item.application = "com.apple.finder"
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt
      item.numberOfCopies = 2

      return HistoryItemDecorator(item)
    }

    // swiftlint:disable:next identifier_name
    private func range(from: Int, to: Int, in item: HistoryItemDecorator) -> Range<String.Index> {
      let startIndex = item.title.startIndex
      let lowerBound = item.title.index(startIndex, offsetBy: from)
      let upperBound = item.title.index(startIndex, offsetBy: to + 1)

      return lowerBound..<upperBound
    }
  }
}
