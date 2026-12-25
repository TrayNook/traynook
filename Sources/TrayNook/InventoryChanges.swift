import InventoryIdentityCore

extension AppModel.PreparedInventory {
  @MainActor mutating func proposeHiddenOwners(current: [String: Int32]) {
    for change in changes where AppModel.rebindsProcess(change, hidden: hidden) {
      if let key = change.key, let pid = change.currentPID { proposedOwners[key] = pid }
    }

    // AX can return to a continuously present window after reporting a
    // different owner or a placeholder. This isn't a new placement request.
    // Recheck even without an AX change, since a competing window can vanish.
    for item in observed {
      let source = item.observation
      guard source.isOnscreen == false, let key = item.identity.persistentKey,
        key == source.bundleIdentifier, hidden.contains(key), !key.hasPrefix("com.apple."),
        let owner = current[key], owner != source.processIdentifier else { continue }
      // A replacement may also have proposed a PID above. In either case
      // an offscreen handoff requires one fresh AX and window pair.
      let verified = source.role == "AXMenuBarItem" && item.manageability.status != .protected
        && AppModel.HiddenSourceRepair.hasSingleBinding(item, in: observed, windows: statusWindows)
      proposedOwners[key] = verified ? source.processIdentifier : nil
    }
  }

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
  /// Offscreen windows have no fallback inventory item. If an entire AX
  /// group disappears, keep only the process identities for review. A gap
  /// must neither authorize input nor force a reveal if the pair returns.
  struct MissingSiblingGroups {
    private var owners: [Int32: String] = [:]

    mutating func record(_ sample: PreparedInventory, previous: [ClassifiedSourceItem]) {
      guard !owners.isEmpty || sample.changes.contains(where: { $0.isSibling && $0.change.kind == .removed })
      else { return }
      let hiddenOwners = Set(sample.hidden.map(AppModel.bundle(ofKey:)))
      for item in previous where item.identity.persistentKey?.contains("#ax:") == true {
        owners[item.observation.processIdentifier] = item.observation.bundleIdentifier
      }
      let verified = Set(sample.observed.compactMap {
        $0.observation.role == "AXMenuBarItem" ? $0.observation.bundleIdentifier : nil
      })
      owners = owners.filter { hiddenOwners.contains($0.value) && !verified.contains($0.value) }
    }

    func possibleSurvivors(in snapshot: InventorySnapshot) -> Set<String> {
      guard !owners.isEmpty else { return [] }
      // Check the returning scan. An intermediate empty row proves no
      // exit, and a new process may overlap the old one's last window.
      guard let windows = snapshot.statusWindows else { return Set(owners.values) }
      var result = Set(windows.compactMap { owners[$0.processIdentifier] })
      result.formUnion(snapshot.items.compactMap { owners[$0.observation.processIdentifier] })
      return result
    }
  }

  /// An offscreen status window may have no AX item for several complete
  /// polls. A continuous native binding can veto a false return, never
  /// authorize a move. Forget it when the window or its process disappears.
  struct HiddenWindowHistory {
    private var owners: [UInt32: Int32] = [:]
    private var hasBaseline = false

    func watches(_ recovery: LayoutRecovery, concealed: Bool) -> Bool {
      concealed || recovery.watchesIdentities || (recovery == .launch && hasBaseline)
    }

    mutating func record(_ sample: PreparedInventory, readiness: LayoutReadiness) {
      // A protected timeout still supplies the native window list. Track
      // published AX bindings so a later gap cannot reset their attempts.
      guard readiness != .unavailable, let windows = sample.statusWindows else { return }
      var known = owners
      for item in sample.observed {
        guard let key = item.identity.persistentKey, sample.hidden.contains(key),
          key == item.observation.bundleIdentifier, let id = item.observation.statusWindowIdentifier else { continue }
        known[id] = item.observation.processIdentifier
      }
      owners.removeAll(keepingCapacity: true)
      for window in windows {
        let id = window.windowIdentifier, pid = window.processIdentifier
        // At launch even an unbound offscreen window may already be hidden.
        // On later polls an unbound newcomer can still acquire its first AX item.
        if (!hasBaseline && !window.isOnscreen) || known[id] == pid { owners[id] = pid }
      }
      hasBaseline = true
    }

    func contains(_ item: RawSourceItemObservation, hidden: Set<String>) -> Bool {
      guard let bundle = item.bundleIdentifier, hidden.contains(bundle),
        let id = item.statusWindowIdentifier else { return false }
      return owners[id] == item.processIdentifier
    }
  }

  /// Persistent identity and window continuity for one change in the AX inventory.
  struct KeyedChange {
    let change: SnapshotChange
    let key: String?
    let currentPID: Int32?
    let windowReplaced: Bool
    let survivorsMayRekey: Bool
    let sameWindowReidentified: Bool

    var isSibling: Bool { key?.contains("#") == true }
    var isRankedSibling: Bool { key?.contains("#w") == true }

    var isSourceReturn: Bool {
      switch change.kind {
      case .created, .processReplaced: !sameWindowReidentified
      // A running app can recreate its status item. Geometry alone could be a user drag.
      case .runtimeMetadataChanged: windowReplaced && !isRankedSibling && !sameWindowReidentified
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
        || survivorsMayRekey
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

  static func keyedChanges(from previous: [ClassifiedSourceItem], to current: [ClassifiedSourceItem],
    survivingGroups: Set<String> = [], continuingHiddenWindow: (RawSourceItemObservation) -> Bool = { _ in false }
  ) -> [KeyedChange] {
    guard previous != current else { return [] }
    let changes = SnapshotDiffer().changes(from: previous, to: current)
    guard !changes.isEmpty else { return [] }

    // One source may produce several changes. Preserve first-match semantics for repeated runtime IDs.
    func byRuntimeID(_ items: [ClassifiedSourceItem]) -> [String: Int] {
      Dictionary(items.indices.map { (items[$0].observation.runtimeID, $0) }, uniquingKeysWith: { first, _ in first })
    }
    let oldIndices = byRuntimeID(previous)
    let newIndices = byRuntimeID(current)
    // A surviving sibling can take the plain bundle key. A poll with only
    // windows must not erase the previous group before that check runs.
    let possibleSingletons = InventoryIndex.windowOnlyBundles(in: current).union(current.compactMap { item in
      item.identity.persistentKey == item.observation.bundleIdentifier ? item.identity.persistentKey : nil
    })
    return changes.map { change in
      let before = change.previousRuntimeID.flatMap { oldIndices[$0] }.map { previous[$0] }
      let after = change.currentRuntimeID.flatMap { newIndices[$0] }.map { current[$0] }
      let old = before?.observation
      let new = after?.observation
      let sameProcess = old != nil && old?.processIdentifier == new?.processIdentifier
      let key = (after ?? before)?.identity.persistentKey
      let collapsed = change.kind == .removed && key?.contains("#") == true
        && old?.bundleIdentifier.map(possibleSingletons.contains) == true
      let returningSingleton = change.kind == .created && key == new?.bundleIdentifier
        && key.map(survivingGroups.contains) == true
      // AX can alternate between two processes or windows while both
      // remain present. A switch back to a known singleton is not a relaunch,
      // even when the AX identifier stayed the same across the switch.
      let sameWindow = key != nil && key == new?.bundleIdentifier && new?.statusWindowIdentifier != nil
        && (new.map(continuingHiddenWindow) == true || (change.kind == .created && previous.contains {
          $0.identity.persistentKey == key && $0.observation.processIdentifier == new?.processIdentifier
            && $0.observation.statusWindowIdentifier == new?.statusWindowIdentifier
        }))
      return KeyedChange(change: change, key: key,
        currentPID: new?.processIdentifier,
        windowReplaced: sameProcess && old?.statusWindowIdentifier != new?.statusWindowIdentifier,
        survivorsMayRekey: collapsed || returningSingleton, sameWindowReidentified: sameWindow)
    }
  }

  /// A source the user placed outside Menu Bar may restart or relaunch without
  /// reopening the hidden section; the controller just adopts its new process.
  static func rebindsProcess(_ change: KeyedChange, hidden: Set<String>) -> Bool {
    guard let key = change.key, hidden.contains(key), !change.windowReplaced, !change.survivorsMayRekey else { return false }
    switch change.change.kind {
    case .processReplaced, .created: return !change.sameWindowReidentified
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
