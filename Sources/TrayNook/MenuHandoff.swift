import Foundation

/// A timeout without evidence leaves the promoted item for explicit return.
/// Once an interface was observed, only its dismissal or owner exit can return it.
@MainActor
enum MenuHandoff {
  enum Sample { case unknown, open, dismissed }

  static func waitForReturn(dismissed: Bool, isPending: () -> Bool, sample: () async -> Sample,
    observing: (Bool) -> Void, ready: @MainActor () async -> Bool,
    now: () -> ContinuousClock.Instant = { .now },
    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(500)) }) async -> Bool {
    let observationLimit = now().advanced(by: .seconds(60))
    var dismissed = dismissed
    var observed = false
    while !Task.isCancelled && isPending() {
      do { try await pause() } catch { return false }
      guard !Task.isCancelled, isPending() else { return false }
      if !dismissed {
        let state = await sample()
        guard !Task.isCancelled, isPending() else { return false }
        switch state {
        case .unknown:
          if !observed && now() >= observationLimit { return false }
        case .open:
          if !observed { observing(true) }
          observed = true
        case .dismissed:
          dismissed = true
          observing(false)
        }
      }
      if dismissed, await ready() { return !Task.isCancelled && isPending() }
    }
    return false
  }
}
