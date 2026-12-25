import InventoryIdentityCore

/// Diff only complete scans. Partial samples can fabricate removals and additions.
struct CompleteSnapshotChangeTracker: Sendable {
  private var previousItems: [ClassifiedSourceItem]?

  mutating func changes(for snapshot: InventorySnapshot, using differ: SnapshotDiffer = SnapshotDiffer()) -> [SnapshotChange] {
    guard snapshot.permission == .granted, snapshot.completeness == .complete else { return [] }
    defer { previousItems = snapshot.items }
    return previousItems.map { differ.changes(from: $0, to: snapshot.items) } ?? []
  }
}
