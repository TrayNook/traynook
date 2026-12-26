import CoreGraphics
import Foundation
import InventoryIdentityCore

// The harness and its helper processes must reserve the same slot width.
let selectiveFixtureLength: CGFloat = ProcessInfo.processInfo.environment["TRAYNOOK_COMPACT_FIXTURES"] == "1" ? 8 : 24

/// Shared by the standalone native checks. A disposable process owns one
/// item, so we can require a distinct offscreen window for every display.
func fixtureIsOffscreen(_ item: ClassifiedSourceItem, in snapshot: InventorySnapshot) -> Bool {
  var count: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
  guard CGGetActiveDisplayList(count, &ids, &count) == .success, ids.count == Int(count),
    let windows = snapshot.statusWindows else { return false }
  let displays = ids.compactMap { DisplayGeometry.bounds(of: $0) }
  return displays.count == ids.count && fixtureIsOffscreen(item.observation, windows: windows, displays: displays)
}

func fixtureIsOffscreen(_ source: RawSourceItemObservation, windows: [StatusWindowState],
  displays: [CGRect]) -> Bool {
  let owned = windows.filter { $0.processIdentifier == source.processIdentifier }
  guard !displays.isEmpty, owned.count == displays.count,
    Set(owned.map(\.windowIdentifier)).count == owned.count,
    source.isOnscreen == false, let frame = source.frame, frame.isUsable,
    owned.contains(where: { $0.windowIdentifier == source.statusWindowIdentifier && $0.frame.contains(frame) })
  else { return false }
  // The left edge is zero only on the primary display. Check each whole
  // window against its row and every display, including displays to its left.
  let rows = displays.sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
  let mirrors = owned.sorted { ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x) }
  return zip(rows, mirrors).allSatisfy { row, window in
    let f = window.frame
    guard window.windowIdentifier != 0, !window.isOnscreen, f.isUsable,
      f.y == row.minY, f.maxX < row.minX else { return false }
    let bounds = CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
    return !displays.contains(where: { $0.intersects(bounds) })
  }
}
