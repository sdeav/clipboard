@MainActor
final class Throttler {
  private let delay: Duration
  private var pending: Task<Void, Never>?

  init(delay: Duration) {
    self.delay = delay
  }

  func schedule(_ action: @escaping @MainActor () -> Void) {
    pending?.cancel()
    let deadline = ContinuousClock.now.advanced(by: delay)
    pending = Task { [weak self] in
      do {
        try await Task.sleep(until: deadline, clock: .continuous)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }

      self?.pending = nil
      action()
    }
  }

  func cancel() {
    pending?.cancel()
    pending = nil
  }
}
