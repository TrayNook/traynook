import CoreGraphics
import Foundation

extension StatusWindowState {
  public var isValid: Bool { processIdentifier > 0 && windowIdentifier > 0 && frame.isUsable }

  /// Only a visible window filling a measured row can stand in for a display copy.
  public var measuredRow: ItemFrame? {
    guard isOnscreen, frame.isUsable, let row = menuBarRow, row.isUsable, row.contains(frame),
      frame.y == row.y, frame.height == row.height else { return nil }
    return row
  }
}

extension Collection where Element == StatusWindowState {
  public var hasUniqueWindowIDs: Bool {
    var ids = Set<UInt32>(minimumCapacity: count)
    return allSatisfy { ids.insert($0.windowIdentifier).inserted }
  }

  /// Never let a duplicate WindowServer ID silently overwrite another binding.
  public func indexedByWindowID() -> [UInt32: StatusWindowState]? {
    var index = [UInt32: StatusWindowState](minimumCapacity: count)
    for window in self {
      guard index.updateValue(window, forKey: window.windowIdentifier) == nil else { return nil }
    }
    return index
  }

  /// One owner's copies must occupy different rows. A second window on the
  /// same row might be an independent sibling.
  public func areVisibleCopies(width: Double) -> Bool {
    var rows = Set<ItemFrame>()
    return allSatisfy { window in
      guard window.frame.width == width, let row = window.measuredRow else { return false }
      return rows.insert(row).inserted
    }
  }
}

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
