import AppKit
import ImageIO

// Reads the dimensions of images and decodes reduced copies of them with ImageIO. Unlike
// drawing an `NSImage` made from the data, this never decodes the full-resolution bitmap,
// which takes 4 bytes per pixel (59 MB for a 5K screenshot), and keeps nothing cached.
nonisolated enum ImageDownsampler {
  struct Metadata: Equatable, Sendable {
    // Pixels of the largest representation, as captured.
    var pixelSize: NSSize
    // Size at 72 dpi, as `NSImage.size` reports it. Screenshots of Retina displays have
    // 144 dpi, so their point size is half their pixel size.
    var pointSize: NSSize
    // Index of the largest representation, e.g. in a TIFF with several icon sizes.
    var index: Int

    // Pixels per point, e.g. 2 for screenshots of Retina displays.
    var scale: CGFloat {
      pointSize.width > 0 ? (pixelSize.width / pointSize.width * 100).rounded() / 100 : 1
    }
  }

  // A decoded image that can be passed from the background task decoding it.
  struct Decoded: @unchecked Sendable {
    let cgImage: CGImage
    let size: NSSize

    var image: NSImage { NSImage(cgImage: cgImage, size: size) }
  }

  private static var sourceOptions: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }

  static func metadata(of data: Data) -> Metadata? {
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }

    return metadata(of: source)
  }

  // Whether the image is a screenshot taken by macOS, which marks them in their Exif comment.
  // Reads the image's properties only, without decoding it.
  static func isScreenshot(_ data: Data) -> Bool {
    screenshotProperties(of: data) != nil
  }

  struct Screenshot: Equatable {
    // When the screenshot was taken, if the image records it.
    var takenAt: Date?
  }

  // Nil for images that aren't screenshots taken by macOS. Reads the image's properties only,
  // without decoding it.
  static func screenshotProperties(of data: Data) -> Screenshot? {
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
          CGImageSourceGetCount(source) > 0,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
          let comment = exif[kCGImagePropertyExifUserComment] as? String,
          comment.trimmingCharacters(in: .whitespacesAndNewlines) == "Screenshot" else {
      return nil
    }

    let takenAt = (exif[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap { exifDateFormatter.date(from: $0) }
    return Screenshot(takenAt: takenAt)
  }

  // Exif dates are in local time, e.g. "2026:12:04 18:15:32".
  private static var exifDateFormatter: DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
    return formatter
  }

  // Decodes the image reduced to fit `bounds` (in points) at `scale` pixels per point.
  // Images are never enlarged; ones fitting already keep their size.
  static func decode(_ data: Data, fitting bounds: NSSize, scale: CGFloat) -> Decoded? {
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
          let metadata = metadata(of: source) else {
      return decodeWithAppKit(data, fitting: bounds, scale: scale)
    }

    let size = fittedSize(metadata.pointSize, in: bounds)
    let longestSide = max(size.width, size.height) * max(scale, 1)
    let maxPixelSize = min(longestSide.rounded(.up), max(metadata.pixelSize.width, metadata.pixelSize.height))
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 1)
    ] as CFDictionary
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, metadata.index, options) else {
      return decodeWithAppKit(data, fitting: bounds, scale: scale)
    }

    return Decoded(cgImage: cgImage, size: size)
  }

  // Decodes the image reduced to `maxPixelSize` pixels on its longest side, never enlarged.
  static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
          let metadata = metadata(of: source) else {
      let size = NSSize(width: maxPixelSize, height: maxPixelSize)
      return decodeWithAppKit(data, fitting: size, scale: 1)?.cgImage
    }

    let longestSide = Int(max(metadata.pixelSize.width, metadata.pixelSize.height))
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(min(maxPixelSize, longestSide), 1)
    ] as CFDictionary
    return CGImageSourceCreateThumbnailAtIndex(source, metadata.index, options)
  }

  // Decodes a thumbnail the image worker made, reduced to `maxPixelSize` pixels on its longest
  // side, into one bitmap of its own: 32-bit BGRA in sRGB, which is drawn as it is.
  static func decodeForDisplay(_ data: Data, maxPixelSize: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
          let metadata = metadata(of: source) else {
      return nil
    }

    let image: CGImage?
    if Int(max(metadata.pixelSize.width, metadata.pixelSize.height)) <= maxPixelSize {
      image = CGImageSourceCreateImageAtIndex(source, metadata.index, sourceOptions)
    } else {
      let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCache: false,
        kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 1)
      ] as CFDictionary
      image = CGImageSourceCreateThumbnailAtIndex(source, metadata.index, options)
    }
    guard let image else { return nil }

    guard let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
      return nil
    }

    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
  }

  // Aspect-fit size of `size` within `bounds`, never larger than `size`.
  static func fittedSize(_ size: NSSize, in bounds: NSSize) -> NSSize {
    guard size.width > 0, size.height > 0 else { return size }

    let ratio = min(bounds.width / size.width, bounds.height / size.height, 1)
    return NSSize(width: size.width * ratio, height: size.height * ratio)
  }

  private static func metadata(of source: CGImageSource) -> Metadata? {
    var largest: Metadata?
    for index in 0..<CGImageSourceGetCount(source) {
      guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
            width > 0, height > 0 else {
        continue
      }

      var dpiWidth = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
      var dpiHeight = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? dpiWidth
      var pixelSize = NSSize(width: width, height: height)
      // Orientations 5 to 8 rotate the image by 90°.
      if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(orientation) {
        pixelSize = NSSize(width: height, height: width)
        swap(&dpiWidth, &dpiHeight)
      }
      let pointSize = NSSize(
        width: pixelSize.width * 72 / (dpiWidth > 0 ? dpiWidth : 72),
        height: pixelSize.height * 72 / (dpiHeight > 0 ? dpiHeight : 72)
      )

      if let current = largest, current.pixelSize.width * current.pixelSize.height >= pixelSize.width * pixelSize.height {
        continue
      }
      largest = Metadata(pixelSize: pixelSize, pointSize: pointSize, index: index)
    }

    return largest
  }

  // For data ImageIO cannot read but AppKit can, e.g. PDF. The image is drawn into a bitmap
  // of the reduced size, so that the full-size one is released.
  private static func decodeWithAppKit(_ data: Data, fitting bounds: NSSize, scale: CGFloat) -> Decoded? {
    guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }

    let size = fittedSize(image.size, in: bounds)
    let width = max(Int((size.width * max(scale, 1)).rounded(.up)), 1)
    let height = max(Int((size.height * max(scale, 1)).rounded(.up)), 1)
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      return nil
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage().map { Decoded(cgImage: $0, size: size) }
  }
}
