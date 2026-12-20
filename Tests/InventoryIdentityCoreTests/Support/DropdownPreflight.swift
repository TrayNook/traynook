import Foundation
import InventoryIdentityCore

struct StatusWindowIdentity: Hashable {
  let pid: Int32
  let id: UInt32
  let display: UInt32
}

/// Include every surviving original window, even if its owner has a saved
/// placement. Space taken by the fixtures may translate an entire row.
func verifiedDropdownWindowCount(before: [StatusWindowIdentity: CGFloat],
  after: [StatusWindowIdentity: CGFloat]) -> Int? {
  var compared = 0
  for row in Dictionary(grouping: before.keys, by: \.display).values where row.count > 1 {
    let common = row.filter { after[$0] != nil }
    guard common.count > 1 else { return nil }
    let first = common.sorted { (before[$0]!, $0.id) < (before[$1]!, $1.id) }
    let last = common.sorted { (after[$0]!, $0.id) < (after[$1]!, $1.id) }
    guard first == last else { return nil }
    compared += common.count
  }
  return compared
}

/// The copied app reconciles new items into Menu Bar before applying its layout.
/// Check offscreen sources too, since moving the separator can expose them.
func dropdownLayoutCoversSources(_ snapshot: InventorySnapshot, allowedKeys: Set<String>) -> Bool {
  guard snapshot.permission == .granted, snapshot.completeness == .complete,
    (0...3).contains(Date().timeIntervalSince(snapshot.capturedAt)) else { return false }
  return snapshot.items.allSatisfy { item in
    guard let bundle = item.observation.bundleIdentifier else { return false }
    if bundle.hasPrefix("com.apple.") { return true }
    guard let key = item.identity.persistentKey else { return false }
    return allowedKeys.contains(key)
  }
}
