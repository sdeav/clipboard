import AppKit

// Does the image work in the image worker service (see ClipboardImageWorker/main.swift), so
// that the memory ImageIO keeps cached stays out of the app. The service is launched on demand
// and exits when idle. Its crashes, hangs and unavailability are failed requests here, never
// failures of the app.
nonisolated final class XPCImageWorker: ImageWorking, @unchecked Sendable {
  static var isAvailable: Bool {
    let url = Bundle.main.bundleURL.appending(path: "Contents/XPCServices/\(serviceBundleName)", directoryHint: .isDirectory)
    return FileManager.default.fileExists(atPath: url.path)
  }

  static let serviceBundleName = "ClipboardImageWorker.xpc"
  // Thumbnails of the largest images take a few seconds; a request taking this long hangs.
  static let defaultTimeout: TimeInterval = 30

  private let serviceName: String
  private let timeout: TimeInterval
  private let lock = NSLock()
  private var connection: NSXPCConnection?

  init(serviceName: String = ImageWorkerService.name, timeout: TimeInterval = defaultTimeout) {
    self.serviceName = serviceName
    self.timeout = timeout
  }

  deinit {
    connection?.invalidate()
  }

  // Process of the running service, e.g. to tell in tests whether it was relaunched.
  var serviceProcessIdentifier: pid_t? {
    lock.withLock { connection?.processIdentifier }.flatMap { $0 > 0 ? $0 : nil }
  }

  var isConnected: Bool { lock.withLock { connection != nil } }

  func thumbnail(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult {
    result(await request(source: source) { proxy, file, data, reply in
      proxy.thumbnail(file: file, data: data, maxPixelSize: maxPixelSize) { reply($0) }
    })
  }

  func preview(of source: ImageSource, maxPixelSize: Int) async -> ThumbnailResult {
    result(await request(source: source) { proxy, file, data, reply in
      proxy.preview(file: file, data: data, maxPixelSize: maxPixelSize) { reply($0) }
    })
  }

  private func result(_ outcome: Outcome<Data?>) -> ThumbnailResult {
    switch outcome {
    case .reply(let data?):
      .made(data)
    case .reply(nil):
      .unreadable
    case .failed:
      .failed
    }
  }

  #if DEBUG
  // Makes the service fail on its next request. Returns whether the service took it.
  func injectFault(_ fault: ImageWorkerFault) async -> Bool {
    let outcome: Outcome<Bool> = await request(source: .data(Data()), retries: 0) { proxy, _, _, reply in
      proxy.injectFault(fault.rawValue) { reply(true) }
    }
    guard case .reply = outcome else { return false }

    return true
  }
  #endif

  private enum Outcome<T: Sendable>: Sendable {
    case reply(T)
    // The service crashed, could not be launched or did not reply in time.
    case failed
  }

  // Sends a request, retrying once when the service exited meanwhile, e.g. as it was idle or
  // crashed. A request without a reply in time is abandoned and not retried: the connection
  // is closed, which makes the service exit, so that it doesn't hold up later requests.
  private func request<T: Sendable>(
    source: ImageSource,
    retries: Int = 1,
    _ send: @escaping @Sendable (ImageWorkerProtocol, FileHandle?, Data?, @escaping @Sendable (T) -> Void) -> Void
  ) async -> Outcome<T> {
    for _ in 0...retries {
      let file: FileHandle?
      let data: Data?
      switch source {
      case .file(let url):
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .failed }
        file = handle
        data = nil
      case .data(let value):
        file = nil
        data = value
      }

      let result: RequestResult<T> = await withCheckedContinuation { continuation in
        let once = ResumeOnce(continuation)
        guard let (connection, proxy) = proxy(errorHandler: { _ in once.resume(.interrupted) }) else {
          once.resume(.interrupted)
          return
        }
        // NSXPCConnection is thread safe.
        nonisolated(unsafe) let requestConnection = connection
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
          if once.resume(.timedOut) {
            self?.abandon(requestConnection)
          }
        }
        send(proxy, file, data) { once.resume(.reply($0)) }
      }
      try? file?.close()
      switch result {
      case .reply(let value):
        return .reply(value)
      case .timedOut:
        return .failed
      case .interrupted:
        continue
      }
    }
    return .failed
  }

  private func proxy(
    errorHandler: @escaping @Sendable (Error) -> Void
  ) -> (NSXPCConnection, ImageWorkerProtocol)? {
    lock.lock()
    defer { lock.unlock() }

    if connection == nil {
      let connection = NSXPCConnection(serviceName: serviceName)
      connection.remoteObjectInterface = NSXPCInterface(with: ImageWorkerProtocol.self)
      connection.invalidationHandler = { [weak self, weak connection] in
        self?.lock.withLock {
          if self?.connection === connection {
            self?.connection = nil
          }
        }
      }
      connection.resume()
      self.connection = connection
    }
    guard let connection,
          let proxy = connection.remoteObjectProxyWithErrorHandler(errorHandler) as? ImageWorkerProtocol else {
      return nil
    }

    return (connection, proxy)
  }

  // Closes the connection of a request that did not complete; the next request opens another.
  private func abandon(_ connection: NSXPCConnection) {
    lock.withLock {
      if self.connection === connection {
        self.connection = nil
      }
    }
    connection.invalidate()
  }
}

private nonisolated enum RequestResult<T: Sendable>: Sendable {
  case reply(T)
  case interrupted
  case timedOut
}

// Resumes a continuation with the first value only, as the reply, the error handler and the
// timeout of a request may all fire.
private nonisolated final class ResumeOnce<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, Never>?

  init(_ continuation: CheckedContinuation<T, Never>) {
    self.continuation = continuation
  }

  // Returns whether this value resumed the continuation.
  @discardableResult
  func resume(_ value: T) -> Bool {
    let continuation = lock.withLock {
      defer { self.continuation = nil }
      return self.continuation
    }
    continuation?.resume(returning: value)
    return continuation != nil
  }
}
