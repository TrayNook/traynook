import InventoryIdentityCore

extension AppModel.PreparedInventory {
  /// A whole application quitting leaves no sibling to inherit a hidden
  /// rank. Require both the original process exit and a clean native row.
  @MainActor mutating func excludeTerminatedRanks(previous: [ClassifiedSourceItem], pending: Set<String>,
    terminated: (Int32, String) -> Bool) {
    guard let statusWindows, !statusWindows.isEmpty else { return }
    let candidates = Set(changes.compactMap { change in
      change.isRankedSibling && change.change.kind == .removed ? change.change.identity?.bundleIdentifier : nil
    })
    for owner in candidates {
      let sources = previous.map(\.observation).filter { $0.bundleIdentifier == owner }
      guard let pid = sources.first?.processIdentifier, pid > 0,
        sources.allSatisfy({ $0.processIdentifier == pid }),
        !pending.contains(where: { AppModel.bundle(ofKey: $0) == owner }),
        !observed.contains(where: { $0.observation.bundleIdentifier == owner || $0.observation.processIdentifier == pid }),
        !statusWindows.contains(where: { $0.processIdentifier == pid }),
        terminated(pid, owner) else { continue }
      changes.removeAll { $0.change.kind == .removed && $0.change.identity?.bundleIdentifier == owner }
    }
  }
}

extension AppModel {
  /// Persistent identity and window continuity for one change in the AX inventory.
  struct KeyedChange {
    let change: SnapshotChange
    let key: String?
    let currentPID: Int32?
    let windowReplaced: Bool
    let becameManageable: Bool
    let survivorsRekeyed: Bool

    var isSibling: Bool { key?.contains("#") == true }
    var isRankedSibling: Bool { key?.contains("#w") == true }

    var isSourceReturn: Bool {
      switch change.kind {
      case .created, .processReplaced: true
      // A running app can recreate its status item. Geometry alone could be a user drag.
      case .runtimeMetadataChanged: becameManageable || (windowReplaced && !isRankedSibling)
      default: false
      }
    }

    // A re-keyed group may inherit any saved placement for this owner,
    // including an offline sibling's. Unknown ownership cannot rule that out.
    private func couldInheritHiddenPlacement(_ hidden: Set<String>) -> Bool {
      guard let owner = change.identity?.bundleIdentifier ?? change.runtimeGroup?.bundleIdentifier else { return true }
      return hidden.contains { AppModel.bundle(ofKey: $0) == owner }
    }

    func requiresReview(hidden: Set<String>) -> Bool {
      if change.identity?.bundleIdentifier.hasPrefix("com.apple.") == true { return false }
      let unstable = change.kind == .ambiguousInventoryChanged
        || (isRankedSibling && (change.kind == .removed || windowReplaced))
        || (isSibling && change.kind == .removed && survivorsRekeyed)
      return unstable && couldInheritHiddenPlacement(hidden)
    }

    /// Ranks are assumed stable across a relaunch (ADR 0009).
    func requiresReveal(known: Set<String>, hidden: Set<String>, verifiedVisible: Set<String>) -> Bool {
      if requiresReview(hidden: hidden) { return true }
      guard let key else { return false } // Runtime-only window rows.
      switch change.kind {
      case .created:
        if key.hasPrefix("com.apple.") { return false }
        if isSibling && !known.contains(key) && couldInheritHiddenPlacement(hidden) { return true }
        return !hidden.contains(key) && !verifiedVisible.contains(key)
      case .processReplaced: return !hidden.contains(key) && !verifiedVisible.contains(key)
      case .removed, .orderChanged, .runtimeMetadataChanged, .ambiguousInventoryChanged: return false
      }
    }
  }

  static func keyedChanges(from previous: [ClassifiedSourceItem], to current: [ClassifiedSourceItem]) -> [KeyedChange] {
    guard previous != current else { return [] }
    let changes = SnapshotDiffer().changes(from: previous, to: current)
    guard !changes.isEmpty else { return [] }

    // One source may produce several changes. Preserve first-match semantics for repeated runtime IDs.
    func byRuntimeID(_ items: [ClassifiedSourceItem]) -> [String: Int] {
      Dictionary(items.indices.map { (items[$0].observation.runtimeID, $0) }, uniquingKeysWith: { first, _ in first })
    }
    let oldIndices = byRuntimeID(previous)
    let newIndices = byRuntimeID(current)
    // When siblings collapse into a single item its key becomes the plain bundle ID.
    let singletons = Set(current.compactMap { item in
      item.identity.persistentKey == item.observation.bundleIdentifier ? item.identity.persistentKey : nil
    })
    return changes.map { change in
      let before = change.previousRuntimeID.flatMap { oldIndices[$0] }.map { previous[$0] }
      let after = change.currentRuntimeID.flatMap { newIndices[$0] }.map { current[$0] }
      let old = before?.observation
      let new = after?.observation
      let sameProcess = old != nil && old?.processIdentifier == new?.processIdentifier
      return KeyedChange(change: change, key: (after ?? before)?.identity.persistentKey,
        currentPID: new?.processIdentifier,
        windowReplaced: sameProcess && old?.statusWindowIdentifier != new?.statusWindowIdentifier,
        becameManageable: old?.role == "UnverifiedStatusWindow" && new?.role == "AXMenuBarItem"
          && after?.manageability.status != .protected,
        survivorsRekeyed: change.kind == .removed && old?.bundleIdentifier.map(singletons.contains) == true)
    }
  }

  /// A source the user placed outside Menu Bar may restart or relaunch without
  /// reopening the hidden section; the controller just adopts its new process.
  static func rebindsProcess(_ change: KeyedChange, hidden: Set<String>) -> Bool {
    guard let key = change.key, hidden.contains(key), !change.windowReplaced else { return false }
    switch change.change.kind {
    case .processReplaced, .created: return true
    default: return false
    }
  }

  static func returnedHiddenKeys(_ changes: [KeyedChange], hidden: Set<String>) -> Set<String> {
    guard !inventoryRequiresReview(changes, hidden: hidden) else { return [] }
    return Set(changes.compactMap { change in
      guard change.isSourceReturn, let key = change.key, hidden.contains(key) else { return nil }
      return key
    })
  }

  static func verifiedVisibleSourceKeys(_ items: [ClassifiedSourceItem],
    inspection: NativeMenuBarController.Inspection) -> Set<String> {
    Set(items.compactMap { item -> String? in
      guard item.observation.isOnscreen == true, item.observation.statusWindowIdentifier != nil,
        inspection.items[item.observation.runtimeID]?.isVerifiedVisible == true else { return nil }
      return item.identity.persistentKey
    })
  }

  static func inventoryRequiresReview(_ changes: [KeyedChange], hidden: Set<String>) -> Bool {
    changes.contains { $0.requiresReview(hidden: hidden) }
  }

  /// A display switch replaces the whole set of windows for an owner. A
  /// partial replacement could instead have reassigned a sibling's rank.
  struct RankedDisplayBindings: Equatable {
    let boundary: ItemFrame
    let windows: [String: StatusWindowState]
  }

  func rankedDisplayBindings(_ prepared: PreparedInventory, review: [KeyedChange],
    inspection: NativeMenuBarController.Inspection) -> RankedDisplayBindings? {
    guard let boundary = inspection.expandedBoundary, let windows = prepared.statusWindows,
      Set(windows.map(\.windowIdentifier)).count == windows.count,
      prepared.observed.allSatisfy({ inspection.items[$0.observation.runtimeID]?.behindBoundary != nil })
    else { return nil }
    let owners = Set(review.compactMap { $0.change.identity?.bundleIdentifier })
    let previous = items.filter { owners.contains($0.observation.bundleIdentifier ?? "") }
    let current = prepared.observed.filter { owners.contains($0.observation.bundleIdentifier ?? "") }
    let oldIDs = Set(previous.compactMap(\.observation.statusWindowIdentifier))
    guard !owners.isEmpty, oldIDs.count == previous.count, !oldIDs.contains(0),
      Set(current.compactMap(\.observation.statusWindowIdentifier)).count == current.count else { return nil }
    // A runtime-only panel may open or close during the switch. It cannot
    // stand in for a missing AX sibling or inherit a sibling's old window.
    func isPanel(_ item: ClassifiedSourceItem) -> Bool {
      item.identity.persistentKey == nil && item.observation.role == "UnverifiedStatusWindow"
        && item.observation.isOnscreen == true
    }
    let oldSiblings = previous.filter { !isPanel($0) }
    let newSiblings = current.filter { !isPanel($0) }
    guard oldSiblings.count == newSiblings.count else { return nil }
    for panel in current.filter(isPanel) {
      let source = panel.observation
      guard let id = source.statusWindowIdentifier, id > 0,
        !oldSiblings.contains(where: { $0.observation.statusWindowIdentifier == id }),
        newSiblings.contains(where: { $0.observation.bundleIdentifier == source.bundleIdentifier
          && $0.observation.processIdentifier == source.processIdentifier }),
        inspection.items[source.runtimeID]?.isVerifiedVisible == true, let frame = source.frame,
        let window = windows.first(where: { $0.windowIdentifier == id }),
        window.isOnscreen, window.processIdentifier == source.processIdentifier,
        window.frame.x == frame.x, window.frame.width == frame.width, window.frame.contains(frame),
        NativeMenuBarController.hiddenSide(frame, boundary: boundary) == false else { return nil }
    }
    var bindings: [String: StatusWindowState] = [:]
    for item in newSiblings {
      let source = item.observation
      guard let key = item.identity.persistentKey, prepared.known.contains(key),
        let old = liveItem(key)?.observation, source.processIdentifier == old.processIdentifier,
        source.processIdentifier > 0, source.role == "AXMenuBarItem", old.role == source.role,
        source.runtimeID == old.runtimeID, old.metadata.identifierCandidate == source.metadata.identifierCandidate,
        let id = source.statusWindowIdentifier, id > 0, !oldIDs.contains(id),
        let window = windows.first(where: { $0.windowIdentifier == id }),
        window.processIdentifier == source.processIdentifier, let frame = source.frame,
        NativeMenuBarController.selectedReturnFrameMatches(frame, window: window.frame),
        let state = inspection.items[source.runtimeID] else { return nil }
      let hidden = prepared.hidden.contains(key)
      guard old.isOnscreen == !hidden, source.isOnscreen == !hidden, window.isOnscreen == !hidden,
        state.behindBoundary == hidden, state.isVerifiedVisible == !hidden,
        NativeMenuBarController.hiddenSide(frame, boundary: boundary) == hidden,
        NativeMenuBarController.hiddenSide(window.frame, boundary: boundary) == hidden,
        bindings.updateValue(window, forKey: key) == nil else { return nil }
    }
    guard !bindings.isEmpty, Set(bindings.values.map(\.windowIdentifier)).count == bindings.count else { return nil }
    return RankedDisplayBindings(boundary: boundary, windows: bindings)
  }
}
