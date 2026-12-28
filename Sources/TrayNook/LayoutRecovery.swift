import Foundation
import InventoryIdentityCore

/// One owner of the saved layout's intent. An attempt can settle only while
/// its token still owns the state. No state stores an input event or a move.
enum LayoutRecovery: Equatable {
  typealias Reason = DiagnosticHistory.Reason
  case launch, idle, temporary, paused
  case waiting(Date, Reason), reserved(ObstacleRetry?), suspended
  case applying(UUID, automatic: Bool, retry: ObstacleRetry? = nil)
  case checking, verified
  case obstructed([ConcealmentObstacle], candidate: Clearance?)
  case review(Reason)

  var deadline: Date? {
    if case let .waiting(date, _) = self { return date }
    if case let .obstructed(_, candidate) = self { return candidate?.confirmedAt }
    return nil
  }

  var pending: Bool {
    if case .obstructed = self { return true }
    return deadline != nil
  }

  var applying: Bool {
    if case .applying = self { return true }
    return false
  }

  var watchesIdentities: Bool {
    switch self {
    case .waiting, .reserved, .obstructed, .applying(_, automatic: true, retry: _): true
    default: false
    }
  }

  var resumesOnOpen: Bool { self == .temporary || self == .idle || self == .launch }

  var status: String {
    switch self {
    case .launch: "launch"
    case .idle: "idle"
    case .temporary: "temporarilyVisible"
    case .paused: "paused"
    case let .waiting(_, reason): "waiting (\(reason.rawValue))"
    case .reserved: "reserved"
    case .applying: "applying"
    case .suspended: "suspended"
    case .checking: "checkingVisibility"
    case .verified: "verifiedVisibility"
    case .obstructed: "waiting (unsafeConcealment)"
    case let .review(reason): "review (\(reason.rawValue))"
    }
  }

  // The compact divider can shift the row during preparation. Carry the
  // obstacle and display forward, without freezing the pre-apply geometry.
  struct ObstacleRetry: Equatable {
    let obstacles: [ConcealmentObstacle]
    let display: UInt32
    let lastPoll: Date

    var waiting: LayoutRecovery { .obstructed(obstacles, candidate: nil) }

    func accepts(_ snapshot: InventorySnapshot, on row: UInt32?, hidden: Set<String>, now: Date = Date()) -> Bool {
      row == display && snapshot.capturedAt > lastPoll
        && clearWindows(in: snapshot, obstacles: obstacles, hidden: hidden, now: now) != nil
    }
  }

  func reservation(at now: Date, launcherObstructed: Bool = false) -> Self? {
    guard let deadline, now >= deadline else { return nil }
    // A previous refusal alone cannot tell us whether the launcher is still
    // clipped. Only the current poll can veto another full preparation.
    if case .waiting(_, .launcherOffscreen) = self, launcherObstructed { return nil }
    guard case let .obstructed(obstacles, candidate?) = self else { return .reserved(nil) }
    return .reserved(ObstacleRetry(obstacles: obstacles, display: candidate.display, lastPoll: candidate.capturedAt))
  }

  var obstacleRetry: ObstacleRetry? {
    switch self {
    case let .reserved(retry), let .applying(_, _, retry): retry
    default: nil
    }
  }

  /// Losing the display invalidates evidence, including partially confirmed
  /// clearance of an obstacle. Never lose an override across sleep or wake.
  func interrupted(concealed: Bool, hasHidden: Bool, suspending: Bool,
    placementInProgress: Bool = false, now: Date = Date()) -> Self {
    // Editing can temporarily empty both hidden lanes while paused.
    if self == .paused { return .paused }
    if case let .obstructed(obstacles, _) = self { return .obstructed(obstacles, candidate: nil) }
    if !suspending && concealed { return .checking }
    guard hasHidden else { return self == .launch ? .launch : .idle }
    if !concealed, let obstacleRetry { return obstacleRetry.waiting }
    let inProgress: Bool = if case .reserved = self { true } else { applying }
    if suspending {
      return concealed || inProgress || deadline != nil || self == .launch
        || placementInProgress ? .suspended : self
    }
    if self == .suspended { return .waiting(now, .environmentChange) }
    if inProgress { return .waiting(now.addingTimeInterval(0.4), .displayUnavailable) }
    return self
  }

  @MainActor func finishing(_ attempt: UUID, error: Error?, refusal: DiagnosticHistory.SavedLayoutFailure? = nil, concealed: Bool,
    hasHidden: Bool, permission: Bool, storageFailed: Bool, now: Date = Date()) -> Self {
    guard case let .applying(current, _, retry) = self, current == attempt else { return self }
    if storageFailed { return .review(.operationFailure) }
    if !hasHidden { return .idle }
    // A surviving divider needs observation and selective returns. Running
    // the whole layout again would expose its peers.
    if concealed { return .checking }
    if !permission { return retry?.waiting ?? .waiting(now, .permissionDenied) }
    guard let error else { return .review(.operationFailure) }
    if let obstacles = NativeMenuBarController.concealmentObstacles(error) {
      return .obstructed(obstacles, candidate: nil)
    }
    let reason = error is CancellationError ? Reason.displayUnavailable
      : NativeMenuBarController.diagnosticReason(error)
    switch reason {
    case .inventoryUnavailable:
      if let retry { return retry.waiting }
      let geometry = refusal?.controlGeometry
      let clipped = refusal?.stage == .compactControlGeometry && geometry?.control == .launcher
        && geometry?.check == .homeOffscreen && geometry?.launcherVisibleWithoutSeparator == false
      return .waiting(now.addingTimeInterval(3), clipped ? .launcherOffscreen : reason)
    case .inputNotIdle, .inputInterrupted, .placementInterrupted, .displayUnavailable:
      return retry?.waiting ?? .waiting(now.addingTimeInterval(0.4), reason)
    default: return .review(reason)
    }
  }

  struct Clearance: Equatable {
    let display: UInt32
    let windows: [StatusWindowState]
    let visibleOwners: [UInt32: String]
    var capturedAt: Date
    var confirmedAt: Date?

    static func roundingOwners(in windows: [StatusWindowState], items: [ClassifiedSourceItem],
      hidden: Set<String>, obstacles: [ConcealmentObstacle]) -> [UInt32: String] {
      var owners: [UInt32: String] = [:]
      for window in windows where window.isOnscreen {
        let pid = window.processIdentifier
        guard let row = window.menuBarRow, row.isUsable, row.contains(window.frame) else { continue }
        let ambiguous = windows.contains { other in
          guard other.windowIdentifier != window.windowIdentifier else { return false }
          if other.processIdentifier == pid { return true }
          return other.isOnscreen && other.frame.y < window.frame.maxY && other.frame.maxY > window.frame.y
            && other.frame.x < window.frame.maxX && other.frame.maxX > window.frame.x
        }
        guard !ambiguous else { continue }
        let sources = items.filter { $0.observation.processIdentifier == pid }
        guard sources.count == 1, let source = sources.first, source.observation.role == "AXMenuBarItem",
          source.observation.isOnscreen == true, source.observation.statusWindowIdentifier == window.windowIdentifier,
          let owner = source.observation.bundleIdentifier, source.identity.persistentKey == owner,
          source.manageability != .protected, !obstacles.contains(where: { $0.pid == pid || $0.owner == owner }),
          !hidden.contains(where: { $0 == owner || $0.hasPrefix(owner + "#") }),
          let frame = source.observation.frame, frame.isUsable, window.frame.contains(frame) else { continue }
        owners[window.windowIdentifier] = owner
      }
      return owners
    }

    // Compare with the first reading, including while input is busy. Allow
    // one point of rounding on one unrelated, visible and isolated AX item.
    func agrees(with next: Self) -> Bool {
      // Every display's copies can stay still while AX switches rows.
      guard display == next.display, windows.count == next.windows.count else { return false }
      var shifted = false
      for (a, b) in zip(windows, next.windows) where a != b {
        guard !shifted, a.windowIdentifier == b.windowIdentifier, a.processIdentifier == b.processIdentifier,
          let owner = visibleOwners[a.windowIdentifier], next.visibleOwners[b.windowIdentifier] == owner,
          a.menuBarRow == b.menuBarRow, a.frame.y == b.frame.y, a.frame.width == b.frame.width,
          a.frame.height == b.frame.height, abs(a.frame.x - b.frame.x) <= 1 else { return false }
        shifted = true
      }
      return true
    }
  }

  private static func clearWindows(in snapshot: InventorySnapshot, obstacles: [ConcealmentObstacle],
    hidden: Set<String>, now: Date) -> [StatusWindowState]? {
    guard snapshot.layoutReadiness == .complete, !hidden.isEmpty,
      (0...3).contains(now.timeIntervalSince(snapshot.capturedAt)),
      let windows = snapshot.statusWindows, !windows.isEmpty,
      windows.allSatisfy({ $0.processIdentifier > 0 && $0.windowIdentifier > 0 && $0.frame.isUsable }),
      Set(windows.map(\.windowIdentifier)).count == windows.count else { return nil }
    for obstacle in obstacles {
      let sources = snapshot.items.filter { $0.observation.bundleIdentifier == obstacle.owner
        || $0.observation.processIdentifier == obstacle.pid }
      let matches = windows.filter(obstacle.tracks)
      if sources.isEmpty && matches.isEmpty { continue }
      if obstacle.onlyKnownPeersRemain(matches, sources: sources) { continue }
      guard hidden.contains(obstacle.owner), !obstacle.owner.hasPrefix("com.apple."),
        sources.count == 1, let item = sources.first, item.observation.role == "AXMenuBarItem",
        item.identity.persistentKey == obstacle.owner, item.manageability != .protected,
        item.observation.processIdentifier == obstacle.pid, item.observation.statusWindowIdentifier == obstacle.window,
        matches.count == 1, matches[0].processIdentifier == obstacle.pid,
        matches[0].windowIdentifier == obstacle.window, item.observation.isOnscreen == matches[0].isOnscreen
      else { return nil }
    }
    return windows
  }

  /// Two independent polls can request a new full safety check. They
  /// never authorize a native move or concealment themselves.
  func observing(_ snapshot: InventorySnapshot?, on display: UInt32?, hidden: Set<String>, now: Date = Date()) -> Self {
    guard case let .obstructed(obstacles, candidate) = self else { return self }
    let waiting = Self.obstructed(obstacles, candidate: nil)
    guard let display, let snapshot,
      let windows = Self.clearWindows(in: snapshot, obstacles: obstacles, hidden: hidden, now: now)
    else { return waiting }
    if let candidate, snapshot.capturedAt <= candidate.capturedAt { return waiting }
    let owners = Clearance.roundingOwners(in: windows, items: snapshot.items, hidden: hidden, obstacles: obstacles)
    let next = Clearance(display: display, windows: windows, visibleOwners: owners, capturedAt: snapshot.capturedAt)
    if var candidate, candidate.agrees(with: next) {
      // Advance the observation time, keeping the original geometry and retry deadline.
      candidate.capturedAt = snapshot.capturedAt
      if candidate.confirmedAt == nil { candidate.confirmedAt = now }
      return .obstructed(obstacles, candidate: candidate)
    }
    return .obstructed(obstacles, candidate: next)
  }
}

/// One divider adjustment covers every currently visible copy. A promoted
/// item can block that adjustment while inventory polling continues.
struct MirrorRefresh {
  typealias Binding = NativeMenuBarController.StatusWindowBinding
  private var refreshed = Set<Binding>()
  private var pending = Set<Binding>()

  mutating func update(visible: Set<Binding>, refresh: () -> Bool) {
    let added = visible.subtracting(refreshed)
    let owners = Set(added.compactMap(\.bundle))
    // Refresh a new owner immediately. For an already adjusted owner,
    // wait for the same new copy twice so transient windows cannot keep
    // resizing the divider. A blocked adjustment stays eligible.
    let newOwner = !owners.isSubset(of: refreshed.compactMap(\.bundle))
    let confirmed = !added.isDisjoint(with: pending)
    if (newOwner || confirmed) && refresh() {
      refreshed = visible
      pending.removeAll()
    } else {
      pending = added
      // Keep the old binding while a replacement is unconfirmed. If the
      // original returns, its adjustment still counts.
      refreshed = refreshed.filter { visible.contains($0) || $0.bundle.map(owners.contains) == true }
    }
  }

  mutating func invalidate(_ key: String) {
    refreshed = refreshed.filter { $0.bundle != key }
    pending = pending.filter { $0.bundle != key }
  }
}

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
