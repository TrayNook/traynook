import InventoryIdentityCore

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

    var requiresReview: Bool {
      if change.kind == .ambiguousInventoryChanged { return true }
      // Re-keyed siblings can inherit another source's saved placement.
      if isRankedSibling && (change.kind == .removed || windowReplaced) { return true }
      return isSibling && change.kind == .removed && survivorsRekeyed
    }

    /// Ranks are assumed stable across a relaunch (ADR 0009).
    func requiresReveal(known: Set<String>, hidden: Set<String>, verifiedVisible: Set<String>) -> Bool {
      if requiresReview { return true }
      guard let key else { return false } // Runtime-only window rows.
      switch change.kind {
      case .created:
        if key.hasPrefix("com.apple.") { return false }
        if isSibling && !known.contains(key) { return true }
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

  static func hiddenSourceRepairKeys(_ changes: [KeyedChange], hidden: Set<String>,
    verifiedVisible: Set<String>) -> Set<String> {
    guard !inventoryRequiresReview(changes) else { return [] }
    return Set(changes.compactMap { change in
      guard change.isSourceReturn, let key = change.key, hidden.contains(key),
        verifiedVisible.contains(key) else { return nil }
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

  static func inventoryRequiresReview(_ changes: [KeyedChange]) -> Bool {
    changes.contains(where: \.requiresReview)
  }
}
