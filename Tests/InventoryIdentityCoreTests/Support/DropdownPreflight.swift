import Foundation
import InventoryIdentityCore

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
