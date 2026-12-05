import AppKit

// Some applications put uncompressed TIFF data on the pasteboard, e.g. 37 MB for a
// 1024×1024 icon with all its sizes. Such data is stored LZW-compressed, which is lossless:
// the compressed data is only used after checking that every representation decodes to the
// same pixels, size, format and color profile.
nonisolated enum TIFFCompressor {
  // Smaller data isn't worth the time.
  static let minimumByteCount = 256 * 1_024

  // Returns the compressed data, or nil to keep the original, e.g. when it is already
  // compressed or compression doesn't save at least a tenth.
  static func compressed(_ data: Data) -> Data? {
    guard data.count >= minimumByteCount, isTIFF(data) else { return nil }

    let originals = NSBitmapImageRep.imageReps(with: data)
    let bitmaps = originals.compactMap { $0 as? NSBitmapImageRep }
    guard !bitmaps.isEmpty, bitmaps.count == originals.count,
          bitmaps.allSatisfy({ !$0.isPlanar }),
          let output = NSBitmapImageRep.tiffRepresentationOfImageReps(in: bitmaps, using: .lzw, factor: 0),
          output.count <= data.count - data.count / 10 else {
      return nil
    }

    let decoded = NSBitmapImageRep.imageReps(with: output).compactMap { $0 as? NSBitmapImageRep }
    guard decoded.count == bitmaps.count, zip(bitmaps, decoded).allSatisfy(isIdentical) else {
      return nil
    }

    return output
  }

  // "II*\0" (little-endian) or "MM\0*" (big-endian).
  private static func isTIFF(_ data: Data) -> Bool {
    let header = [UInt8](data.prefix(4))
    return header == [0x49, 0x49, 0x2A, 0x00] || header == [0x4D, 0x4D, 0x00, 0x2A]
  }

  private static func isIdentical(_ lhs: NSBitmapImageRep, _ rhs: NSBitmapImageRep) -> Bool {
    guard lhs.pixelsWide == rhs.pixelsWide, lhs.pixelsHigh == rhs.pixelsHigh, lhs.size == rhs.size,
          lhs.bitsPerSample == rhs.bitsPerSample, lhs.samplesPerPixel == rhs.samplesPerPixel,
          lhs.bitsPerPixel == rhs.bitsPerPixel, lhs.bytesPerRow == rhs.bytesPerRow,
          lhs.hasAlpha == rhs.hasAlpha, lhs.bitmapFormat == rhs.bitmapFormat,
          lhs.isPlanar == rhs.isPlanar, lhs.colorSpaceName == rhs.colorSpaceName,
          lhs.value(forProperty: .colorSyncProfileData) as? Data == rhs.value(forProperty: .colorSyncProfileData) as? Data,
          let lhsData = lhs.bitmapData, let rhsData = rhs.bitmapData else {
      return false
    }

    return memcmp(lhsData, rhsData, lhs.bytesPerPlane) == 0
  }
}
