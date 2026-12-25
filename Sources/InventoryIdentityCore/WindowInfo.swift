import CoreGraphics
import Foundation

// Keep WindowServer's dictionaries in their native representation. Most windows
// need just one lookup (layer or owner), even on a desktop with hundreds of windows.
extension NSDictionary {
  public var windowLayer: Int? { self[kCGWindowLayer] as? Int }
  public var windowPID: Int32? { self[kCGWindowOwnerPID] as? Int32 }
  public var windowID: UInt32? { self[kCGWindowNumber] as? UInt32 }
  public var windowBounds: CGRect? {
    guard let bounds = self[kCGWindowBounds] as? NSDictionary else { return nil }
    return CGRect(dictionaryRepresentation: bounds as CFDictionary)
  }

  /// WindowServer omits the key for offscreen windows. Malformed values are unknown.
  public var windowIsOnscreen: Bool? {
    guard let value = self[kCGWindowIsOnscreen] else { return false }
    guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
    return value as? Bool
  }
}

extension Collection {
  /// Native input needs one unambiguous binding. Stop as soon as a second matches.
  @inlinable public func only(where matches: (Element) -> Bool) -> Element? {
    var found: Index?
    for index in indices where matches(self[index]) {
      guard found == nil else { return nil }
      found = index
    }
    return found.map { self[$0] }
  }
}
