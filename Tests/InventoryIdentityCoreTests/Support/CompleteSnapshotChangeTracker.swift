import Foundation

import InventoryIdentityCore

/// Retains the last complete inventory baseline. Denied or incomplete scans
/// never replace it, because diffing a partial snapshot can fabricate removals
/// and later additions that are unsafe to act on.
struct CompleteSnapshotChangeTracker: Sendable {
  private var previousItems: [ClassifiedSourceItem]?

  init() {}

  mutating func changes(
    for snapshot: InventorySnapshot,
    using differ: SnapshotDiffer = SnapshotDiffer()
  ) -> [SnapshotChange] {
    guard
      snapshot.permission == .granted,
      snapshot.completeness == .complete
    else {
      return []
    }

    let changes =
      previousItems.map {
        differ.changes(from: $0, to: snapshot.items)
      } ?? []
    previousItems = snapshot.items
    return changes
  }
}
