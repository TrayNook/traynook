import InventoryIdentityCore

/// Built once per changed inventory. Only unique identities can be used for actions.
final class InventoryIndex {
  let items: [ClassifiedSourceItem]
  private var unique: [String: Int] = [:]
  private var duplicates: Set<String> = []
  private var unresolvedBundles: Set<String> = []
  let windowOnlyBundles: Set<String>
  private var owners: [String: Set<Int32>] = [:]
  private var orderedKeys: [String] = []

  init(_ items: [ClassifiedSourceItem]) {
    self.items = items
    windowOnlyBundles = Self.windowOnlyBundles(in: items)
    for (index, item) in items.enumerated() {
      let bundle = item.observation.bundleIdentifier ?? ""
      owners[bundle, default: []].insert(item.observation.processIdentifier)
      guard let key = item.identity.persistentKey else {
        unresolvedBundles.insert(bundle)
        continue
      }
      guard !duplicates.contains(key) else { continue }
      if unique[key] == nil {
        unique[key] = index
        orderedKeys.append(key)
      } else {
        unique.removeValue(forKey: key)
        duplicates.insert(key)
      }
    }
  }

  func matching(_ observed: [ClassifiedSourceItem], displayed: InventoryIndex) -> InventoryIndex {
    if observed == items { return self }
    if self !== displayed && observed == displayed.items { return displayed }
    return InventoryIndex(observed)
  }

  static func windowOnlyBundles(in items: [ClassifiedSourceItem]) -> Set<String> {
    var bundles = Set(items.compactMap {
      $0.observation.role == "UnverifiedStatusWindow" ? $0.observation.bundleIdentifier : nil
    })
    guard !bundles.isEmpty else { return [] }
    for item in items where item.observation.role == "AXMenuBarItem" {
      if let bundle = item.observation.bundleIdentifier { bundles.remove(bundle) }
    }
    return bundles
  }

  subscript(key: String) -> ClassifiedSourceItem? { unique[key].map { items[$0] } }

  /// A missing match can mean either a closed app or an ambiguous live source.
  func isUnresolved(_ key: String, bundle: String) -> Bool {
    duplicates.contains(key) || unresolvedBundles.contains(bundle)
  }

  func changedOwners(since previous: InventoryIndex) -> Set<String> {
    Set(owners.keys).union(previous.owners.keys).filter { owners[$0] != previous.owners[$0] }
  }

  func mayIncludeOwner(in bundles: Set<String>) -> Bool {
    owners[""] != nil || bundles.contains { owners[$0] != nil }
  }

  /// Keep closed applications, but forget transient system items once they disappear.
  func reconciling(_ layout: SavedLayout, known: Set<String>) -> SavedLayout {
    var next = layout
    // A window without an AX tree proves neither a new key nor the loss of an old one.
    next.items.removeAll {
      $0.id.hasPrefix("com.apple.") && unique[$0.id] == nil
        && !windowOnlyBundles.contains(AppModel.bundle(ofKey: $0.id))
    }
    for key in orderedKeys where !known.contains(key) {
      if key.hasPrefix("com.apple.") && unique[key] == nil { continue }
      next.items.append(SavedItem(id: key))
    }
    return next
  }
}
