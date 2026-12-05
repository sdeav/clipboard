import AppKit
import Foundation
import UniformTypeIdentifiers

// Makes thumbnails and previews for the app in a process of its own. ImageIO keeps
// decoded buffers cached in the process using it; here they go away when the service exits
// once idle, instead of staying in the app for good. A crash of the service, e.g. as it ran
// out of memory on a huge image, leaves the app running.
final class ImageWorker: NSObject, ImageWorkerProtocol, @unchecked Sendable {
  // Requests are handled one at a time, so that only one image is in memory.
  private let queue = DispatchQueue(label: "com.sdeav.Clipboard.ImageWorker.work", qos: .utility)
  private let lock = NSLock()
  private var activeRequests = 0
  // Changes with every request, so that only the exit scheduled after the last one happens.
  private var idleGeneration = 0
  #if DEBUG
  private var fault: ImageWorkerFault?
  #endif

  // Exits once no request arrived for this long; the app relaunches it on its next request.
  static let idleTimeout: TimeInterval = 10

  func thumbnail(file: FileHandle?, data: Data?, maxPixelSize: Int, reply: @escaping @Sendable (Data?) -> Void) {
    perform {
      guard let data = Self.source(file: file, data: data)?.load() else {
        reply(nil)
        return
      }

      reply(Self.thumbnail(of: data, maxPixelSize: maxPixelSize))
    }
  }

  func preview(file: FileHandle?, data: Data?, maxPixelSize: Int, reply: @escaping @Sendable (Data?) -> Void) {
    perform {
      guard let data = Self.source(file: file, data: data)?.load(),
            let decoded = ImageDownsampler.decode(data, maxPixelSize: maxPixelSize) else {
        reply(nil)
        return
      }

      reply(PreviewBitmap.encode(decoded))
    }
  }

  #if DEBUG
  func injectFault(_ fault: Int, reply: @escaping @Sendable () -> Void) {
    lock.withLock { self.fault = ImageWorkerFault(rawValue: fault) }
    reply()
  }
  #endif

  // The app gives up on requests that take too long by closing its connection. The request
  // may never finish, and would hold up the ones after it, so the service exits; the app
  // relaunches it on its next request.
  func connectionDidClose() {
    guard lock.withLock({ activeRequests > 0 }) else { return }

    // Not from the connection's queue, which exit handlers may wait for.
    DispatchQueue.global(qos: .userInitiated).async { exit(0) }
  }

  // Exits `idleTimeout` after the last request completed, unless another one arrived since.
  func scheduleIdleExit() {
    let generation = lock.withLock { idleGeneration }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.idleTimeout) { [self] in
      guard lock.withLock({ activeRequests == 0 && idleGeneration == generation }) else { return }

      // A request arriving while the service exits fails, and is retried by the app.
      exit(0)
    }
  }

  // PNG of the image reduced to `maxPixelSize` on its longest side, never enlarged.
  static func thumbnail(of data: Data, maxPixelSize: Int) -> Data? {
    guard let decoded = ImageDownsampler.decode(data, maxPixelSize: maxPixelSize) else { return nil }

    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, decoded, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }

    return output as Data
  }

  private func perform(_ work: @escaping @Sendable () -> Void) {
    lock.withLock {
      activeRequests += 1
      idleGeneration += 1
    }
    queue.async { [self] in
      #if DEBUG
      switch lock.withLock({ () -> ImageWorkerFault? in defer { fault = nil }; return fault }) {
      case .crash:
        kill(getpid(), SIGKILL)
      case .hang:
        Thread.sleep(forTimeInterval: 3_600)
      case nil:
        break
      }
      #endif
      autoreleasepool(invoking: work)
      lock.withLock { activeRequests -= 1 }
      scheduleIdleExit()
    }
  }

  // The payload file is mapped rather than read, so that its pages are read as decoded and
  // never count as the service's own memory.
  private static func source(file: FileHandle?, data: Data?) -> ImageSource? {
    if let file {
      defer { try? file.close() }
      return map(file).map { .data($0) }
    }
    return data.map { .data($0) }
  }

  private static func map(_ file: FileHandle) -> Data? {
    let descriptor = file.fileDescriptor
    var status = stat()
    guard fstat(descriptor, &status) == 0, status.st_size > 0 else {
      return try? file.readToEnd()
    }

    let length = Int(status.st_size)
    guard let address = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0), address != MAP_FAILED else {
      return try? file.readToEnd()
    }
    return Data(bytesNoCopy: address, count: length, deallocator: .custom { address, length in
      munmap(address, length)
    })
  }
}

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
  let worker = ImageWorker()

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
    connection.exportedInterface = NSXPCInterface(with: ImageWorkerProtocol.self)
    connection.exportedObject = worker
    connection.invalidationHandler = { [worker] in worker.connectionDidClose() }
    connection.resume()
    return true
  }
}

let delegate = ServiceDelegate()
delegate.worker.scheduleIdleExit()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
