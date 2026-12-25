import Foundation

public struct SnapshotDiffer: Sendable {
  public init() {}

  /// An ambiguous item on either side makes the whole group runtime-only.
  /// Index those groups once, and skip runtime grouping entirely for unique snapshots.
  private struct Index {
    var unique: [ProvisionalIdentityKey: Int] = [:]
    var groups: [RuntimeInventoryGroupKey: [String]] = [:]

    init(_ items: [ClassifiedSourceItem], ambiguous: Set<RuntimeInventoryGroupKey>) {
      var duplicates: Set<ProvisionalIdentityKey> = []
      unique.reserveCapacity(items.count)
      for i in items.indices {
        let item = items[i]
        if !ambiguous.isEmpty {
          let group = item.observation.runtimeGroup
          if ambiguous.contains(group) {
            groups[group, default: []].append(item.observation.runtimeID)
            continue
          }
        }
        guard let key = item.identity.provisionalKey else { continue }
        if unique.updateValue(i, forKey: key) != nil { duplicates.insert(key) }
      }
      for key in duplicates { unique.removeValue(forKey: key) }
    }
  }

  public func changes(from previous: [ClassifiedSourceItem], to current: [ClassifiedSourceItem]) -> [SnapshotChange] {
    var ambiguous: Set<RuntimeInventoryGroupKey> = []
    for items in [previous, current] {
      for item in items where item.identity.status == .ambiguous {
        ambiguous.insert(item.observation.runtimeGroup)
      }
    }
    let old = Index(previous, ambiguous: ambiguous)
    let new = Index(current, ambiguous: ambiguous)
    var changes: [SnapshotChange] = []
    for (key, index) in old.unique {
      let before = previous[index].observation
      guard let next = new.unique[key] else {
        changes.append(.init(kind: .removed, identity: key, previousRuntimeID: before.runtimeID, currentRuntimeID: nil))
        continue
      }
      let after = current[next].observation
      func append(_ kind: SnapshotChangeKind) {
        changes.append(.init(kind: kind, identity: key,
          previousRuntimeID: before.runtimeID, currentRuntimeID: after.runtimeID))
      }
      if before.processIdentifier != after.processIdentifier { append(.processReplaced) }
      if before.observedOrder != after.observedOrder { append(.orderChanged) }
      if before.role != after.role || before.frame != after.frame || before.metadata != after.metadata
        || before.actions != after.actions || before.statusWindowIdentifier != after.statusWindowIdentifier {
        append(.runtimeMetadataChanged)
      }
    }
    for (key, index) in new.unique where old.unique[key] == nil {
      changes.append(.init(kind: .created, identity: key,
        previousRuntimeID: nil, currentRuntimeID: current[index].observation.runtimeID))
    }
    // Sort only emitted changes. Stable sorting preserves the update order for each key.
    changes.sort { $0.identity!.diagnosticDescription < $1.identity!.diagnosticDescription }
    for group in ambiguous.sorted(by: { $0.diagnosticDescription < $1.diagnosticDescription }) {
      let before = old.groups[group] ?? [], after = new.groups[group] ?? []
      guard before.count != after.count || Set(before) != Set(after) else { continue }
      changes.append(.init(kind: .ambiguousInventoryChanged, runtimeGroup: group,
        previousRuntimeID: before.count == 1 ? before.first : nil,
        currentRuntimeID: after.count == 1 ? after.first : nil,
        previousCount: before.count, currentCount: after.count))
    }
    return changes
  }
}

private extension RawSourceItemObservation {
  var runtimeGroup: RuntimeInventoryGroupKey {
    let bundle = normalizedIdentifier(bundleIdentifier)
    return RuntimeInventoryGroupKey(bundleIdentifier: bundle,
      processIdentifierFallback: bundle == nil ? processIdentifier : nil)
  }
}
