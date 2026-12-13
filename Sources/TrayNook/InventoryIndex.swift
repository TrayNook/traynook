import InventoryIdentityCore

/// Built once per changed inventory. Only unique identities can be used for actions.
struct InventoryIndex {
  private var unique: [String: ClassifiedSourceItem] = [:]
  private var duplicates: Set<String> = []
  private var unresolvedBundles: Set<String> = []
  private var owners: [String: Set<Int32>] = [:]
  private var orderedKeys: [String] = []

  init(_ items: [ClassifiedSourceItem]) {
    for item in items {
      let bundle = item.observation.bundleIdentifier ?? ""
      owners[bundle, default: []].insert(item.observation.processIdentifier)
      guard let key = item.identity.persistentKey else {
        unresolvedBundles.insert(bundle)
        continue
      }
      guard !duplicates.contains(key) else { continue }
      if unique[key] == nil {
        unique[key] = item
        orderedKeys.append(key)
      } else {
        unique.removeValue(forKey: key)
        duplicates.insert(key)
      }
    }
  }

  subscript(key: String) -> ClassifiedSourceItem? { unique[key] }

  /// A missing match can mean either a closed app or an ambiguous live source.
  func isUnresolved(_ key: String, bundle: String) -> Bool {
    duplicates.contains(key) || unresolvedBundles.contains(bundle)
  }

  func changedOwners(since previous: Self) -> Set<String> {
    Set(owners.keys).union(previous.owners.keys).filter { owners[$0] != previous.owners[$0] }
  }

  /// Keep closed applications, but forget transient system items once they disappear.
  func reconciling(_ layout: SavedLayout, known: Set<String>) -> SavedLayout {
    var next = layout
    next.items.removeAll { $0.id.hasPrefix("com.apple.") && unique[$0.id] == nil }
    for key in orderedKeys where !known.contains(key) {
      if key.hasPrefix("com.apple.") && unique[key] == nil { continue }
      next.items.append(SavedItem(id: key))
    }
    return next
  }
}
