import Foundation
import InventoryIdentityCore

/// Only user-requested placements can wait here. Never replay a proxy activation.
/// An interrupted batch yields the native operation immediately, including when
/// several pickers were edited before the interruption.
struct PlacementBacklog {
  struct Request {
    let source: ClassifiedSourceItem
    let destination: Placement
    let interruptions: Int

    @MainActor func matches(_ item: ClassifiedSourceItem?, destination: Placement?) -> Bool {
      guard let item, destination == self.destination,
        let window = source.observation.statusWindowIdentifier, window != 0,
        item.observation.statusWindowIdentifier == window else { return false }
      return NativeMenuBarController.preservesSourceIdentity(original: source, current: item)
    }
  }

  private(set) var requests: [String: Request] = [:]
  private(set) var paused = false
  var isWaiting: Bool { !requests.isEmpty && !paused }

  mutating func deferMove(_ key: String, source: ClassifiedSourceItem, to destination: Placement,
    priorInterruptions: Int) {
    let count = priorInterruptions + 1
    requests[key] = Request(source: source, destination: destination, interruptions: count)
    if count >= 3 { paused = true }
  }

  mutating func hold(_ key: String, source: ClassifiedSourceItem, to destination: Placement) {
    requests[key] = Request(source: source, destination: destination, interruptions: 0)
    paused = true
  }

  mutating func remove(_ key: String) {
    requests.removeValue(forKey: key)
    if requests.isEmpty { paused = false }
  }

  mutating func togglePause() {
    guard !requests.isEmpty else { return }
    paused.toggle()
    if !paused {
      requests = requests.mapValues { Request(source: $0.source, destination: $0.destination, interruptions: 0) }
    }
  }
}

/// One wakeup per display burst or retry. Only the cheap input check repeats
/// while the user is moving the pointer. The callback requests a fresh scan.
@MainActor
final class RecoveryScheduler {
  private var pending: Task<Void, Never>?

  func schedule(after delay: Duration, ready: @escaping @MainActor () -> Bool,
    refresh: @escaping @MainActor () -> Void) {
    cancel()
    pending = Task {
      do {
        try await Task.sleep(for: delay)
        while !Task.isCancelled && !ready() { try await Task.sleep(for: .milliseconds(200)) }
        guard !Task.isCancelled else { return }
        refresh()
      } catch { return }
    }
  }

  func cancel() {
    pending?.cancel()
    pending = nil
  }

  deinit { pending?.cancel() }
}
