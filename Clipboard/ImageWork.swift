import AppKit
import Compression
import ImageIO

// Compiled into both the app and the image worker service. The app never decodes original
// images itself: their thumbnails and previews are made by the service only, thumbnails as
// PNG files and previews as `PreviewBitmap`s.

// An image to process: a payload file, read memory mapped, or data in memory.
nonisolated enum ImageSource: Sendable {
  case file(URL)
  case data(Data)

  func load() -> Data? {
    switch self {
    case .file(let url):
      try? Data(contentsOf: url, options: .mappedIfSafe)
    case .data(let data):
      data
    }
  }
}

// A preview as stored on disk: the pixels of the image reduced to the size it is displayed at,
// 32-bit BGRA with premultiplied alpha in sRGB, compressed losslessly with LZFSE after a
// 16-byte header ("CBP1", width, height, reserved). The app decompresses them into a mapped
// buffer of its own, which is drawn as it is: unlike decoding a PNG with ImageIO, this neither
// keeps buffers cached in the app nor needs the image worker.
nonisolated enum PreviewBitmap {
  private static let magic: UInt32 = 0x3150_4243 // "CBP1"
  private static let headerSize = 16
  private static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

  static func encode(_ image: CGImage) -> Data? {
    let width = image.width
    let height = image.height
    let bytesPerRow = width * 4
    let length = bytesPerRow * height
    guard width > 0, height > 0, let pixels = MappedBuffer(length: length),
          let context = CGContext(
            data: pixels.address, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bitmapInfo
          ) else {
      return nil
    }

    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    var output = Data(count: headerSize + length + 4_096)
    let compressedLength = output.withUnsafeMutableBytes { bytes -> Int in
      let base = bytes.baseAddress!
      for (index, value) in [magic, UInt32(width), UInt32(height), 0].enumerated() {
        base.storeBytes(of: value.littleEndian, toByteOffset: index * 4, as: UInt32.self)
      }
      return compression_encode_buffer(
        base.advanced(by: headerSize).assumingMemoryBound(to: UInt8.self), bytes.count - headerSize,
        pixels.address.assumingMemoryBound(to: UInt8.self), length, nil, COMPRESSION_LZFSE
      )
    }
    guard compressedLength > 0 else { return nil }

    output.count = headerSize + compressedLength
    return output
  }

  static func decode(_ data: Data) -> CGImage? {
    guard data.count > headerSize else { return nil }

    let header = data.withUnsafeBytes { bytes in
      (0..<4).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
    }
    let width = Int(header[1])
    let height = Int(header[2])
    let bytesPerRow = width * 4
    // At most 16K pixels on a side, so that a damaged file cannot allocate much.
    guard header[0] == magic, (1...16_384).contains(width), (1...16_384).contains(height),
          let pixels = MappedBuffer(length: bytesPerRow * height) else {
      return nil
    }

    let decodedLength = data.withUnsafeBytes { bytes in
      compression_decode_buffer(
        pixels.address.assumingMemoryBound(to: UInt8.self), pixels.length,
        bytes.baseAddress!.advanced(by: headerSize).assumingMemoryBound(to: UInt8.self), bytes.count - headerSize,
        nil, COMPRESSION_LZFSE
      )
    }
    guard decodedLength == pixels.length, let provider = pixels.dataProvider() else { return nil }

    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
    )
  }
}

// Memory mapped for one bitmap and returned to the system as soon as it is released, rather
// than kept by the allocator for reuse like large allocations are.
private nonisolated final class MappedBuffer {
  let address: UnsafeMutableRawPointer
  let length: Int
  private var isOwned = true

  init?(length: Int) {
    guard length > 0,
          let address = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
          address != MAP_FAILED else {
      return nil
    }

    self.address = address
    self.length = length
  }

  deinit {
    if isOwned {
      munmap(address, length)
    }
  }

  // Hands the buffer to an image, which unmaps it once released.
  func dataProvider() -> CGDataProvider? {
    let provider = CGDataProvider(dataInfo: nil, data: address, size: length) { _, data, size in
      munmap(UnsafeMutableRawPointer(mutating: data), size)
    }
    isOwned = provider == nil
    return provider
  }
}

// Interface of the image worker service, see `XPCImageWorker`. Images are passed as a file
// handle of the payload file, which the sandboxed service cannot open itself, or as data.
@objc(ClipboardImageWorkerProtocol)
nonisolated protocol ImageWorkerProtocol {
  // Replies with the PNG of the image reduced to `maxPixelSize` on its longest side, or nil
  // when the image cannot be read.
  func thumbnail(
    file: FileHandle?,
    data: Data?,
    maxPixelSize: Int,
    reply: @escaping @Sendable (_ thumbnail: Data?) -> Void
  )

  // Replies with the `PreviewBitmap` of the image reduced to `maxPixelSize` on its longest
  // side, or nil when the image cannot be read.
  func preview(
    file: FileHandle?,
    data: Data?,
    maxPixelSize: Int,
    reply: @escaping @Sendable (_ preview: Data?) -> Void
  )

  #if DEBUG
  // Makes the service fail on its next request, see `ImageWorkerFault`. Replies once set.
  func injectFault(_ fault: Int, reply: @escaping @Sendable () -> Void)
  #endif
}

#if DEBUG
// Failures of the service for testing that the app survives them.
nonisolated enum ImageWorkerFault: Int {
  // The service is killed, like by a crash or for using too much memory.
  case crash = 1
  // The request never completes.
  case hang = 2
}
#endif

nonisolated enum ImageWorkerService {
  static let name = "com.sdeav.Clipboard.ImageWorker"
}
