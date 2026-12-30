import ApplicationServices
import InventoryIdentityCore
import Testing
@testable import TrayNook

enum TimeoutInventory {
  static let displays = [CGRect(x: 0, y: 0, width: 1728, height: 1117),
    CGRect(x: -700, y: -1692, width: 3008, height: 1692)]
  static let boundary = ItemFrame(x: -1881, y: 6.5, width: 3026, height: 24)

  // The unresponsive owner contributes no AX item at all when both copies
  // are offscreen. The selected owner still answers and offers AXPress.
  static func hiddenTimeout(_ change: String = "") -> InventorySnapshot {
    let target = ItemFrame(x: -1919, y: 0, width: 38, height: 37)
    let items = IdentityAssessor().classify([
      RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100, bundleIdentifier: "example.hidden",
        applicationName: nil, role: "AXMenuBarItem", frame: target, actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: false, statusWindowIdentifier: 100)
    ])
    var windows = [
      StatusWindowState(processIdentifier: 100, windowIdentifier: 100, frame: target, isOnscreen: false),
      StatusWindowState(processIdentifier: 102, windowIdentifier: 102,
        frame: ItemFrame(x: -2097, y: 0, width: 32, height: 37), isOnscreen: change == "bothStale"),
      StatusWindowState(processIdentifier: 102, windowIdentifier: 103,
        frame: ItemFrame(x: ["desktop", "visible"].contains(change) ? -600 : -1519, y: change == "sibling" ? 0 : -1692,
          width: change == "width" ? 33 : 32, height: 24),
        isOnscreen: ["visible", "staleMirror", "bothStale", "measured"].contains(change),
        menuBarRow: change == "measured" ? .init(x: -1600, y: -1692, width: 3008, height: 24) : nil)
    ]
    if change == "single" { windows.removeLast() }
    if change == "missing" { windows.removeLast(2) }
    if change == "duplicate" { windows.append(windows[1]) }
    let failure = AccessibilityScanFailure(processIdentifier: 102, bundleIdentifier: "example.slow",
      operation: .message, errorCode: change == "error" ? AXError.invalidUIElement.rawValue : AXError.cannotComplete.rawValue,
      elapsedMilliseconds: 204, budgetExceeded: false)
    return InventorySnapshot(capturedAt: change == "expired" ? .distantPast : Date(),
      permission: change == "denied" ? .denied : .granted, completeness: .incomplete, items: items,
      statusWindowRuntimeIDs: change == "unbound" ? [] : Set(windows.map(\.windowIdentifier)),
      statusWindows: windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 254, inspectedApplicationCount: 2, sourceItemCount: items.count,
        incompleteApplicationCount: change == "mixed" ? 2 : 1, cannotCompleteApplicationCount: 1,
        firstFailures: [failure], budgetExceeded: change == "budget"))
  }

  static func snapshot(_ change: String = "") -> InventorySnapshot {
    let source = ItemFrame(x: 1000, y: 0, width: 38, height: 37)
    let protected = ItemFrame(x: 1038, y: 0, width: 32, height: 37)
    let main = ItemFrame(x: 0, y: 0, width: 1728, height: 37)
    let external = ItemFrame(x: -700, y: -1692, width: 3008, height: 24)
    let items = IdentityAssessor().classify([
      RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100, bundleIdentifier: "example.hidden",
        applicationName: nil, role: "AXMenuBarItem", frame: source, actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: true, statusWindowIdentifier: 100),
      RawSourceItemObservation(runtimeID: "102:window:102", processIdentifier: 102, bundleIdentifier: "example.slow",
        applicationName: nil, role: change == "actionable" ? "AXMenuBarItem" : "UnverifiedStatusWindow",
        frame: protected, actions: [], metadata: LiveAccessibilityMetadata(), observedOrder: 1,
        isOnscreen: true, statusWindowIdentifier: 102)
    ])
    var windows = [
      StatusWindowState(processIdentifier: 100, windowIdentifier: 100, frame: source, isOnscreen: true, menuBarRow: main),
      StatusWindowState(processIdentifier: change == "owner" ? 103 : 102, windowIdentifier: 102,
        frame: change == "geometry" ? source : protected, isOnscreen: change != "offscreen", menuBarRow: main),
    ]
    if change == "sibling" || change == "duplicate" {
      windows.append(.init(processIdentifier: 102, windowIdentifier: change == "sibling" ? 103 : 102,
        frame: protected, isOnscreen: true, menuBarRow: main))
    }
    if change.hasPrefix("mirror") {
      windows.append(.init(processIdentifier: 102, windowIdentifier: 103,
        frame: ItemFrame(x: 1774, y: -1692, width: change == "mirrorWidth" ? 33 : 32, height: 24),
        isOnscreen: change != "mirrorHidden", menuBarRow: change == "mirrorUnknown" ? nil : external))
    }
    let failure = AccessibilityScanFailure(processIdentifier: 102,
      bundleIdentifier: change == "bundle" ? "example.other" : "example.slow",
      operation: change == "actions" ? .actions : .message,
      errorCode: change == "error" ? AXError.invalidUIElement.rawValue : AXError.cannotComplete.rawValue,
      elapsedMilliseconds: 204, budgetExceeded: false)
    let capturedAt = change == "stale" ? Date.distantPast : change == "future" ? .distantFuture : Date()
    return InventorySnapshot(capturedAt: capturedAt,
      permission: change == "denied" ? .denied : .granted, completeness: .incomplete,
      items: change == "missing" ? [items[0]] : items, statusWindowRuntimeIDs: Set(windows.map(\.windowIdentifier)),
      statusWindows: change == "unavailable" ? nil : windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 267, inspectedApplicationCount: 2, sourceItemCount: 2,
        incompleteApplicationCount: change == "unaccounted" ? 2 : 1, cannotCompleteApplicationCount: 1,
        firstFailures: [failure], budgetExceeded: change == "budget"))
  }
}

@Suite("Layout with unresponsive owners")
struct TimeoutInventoryTests {
  @Test("An unrelated hidden timeout can permit a dropdown check but never layout changes",
    arguments: ["single", "mirrored", "sibling", "visible", "width", "desktop", "missing", "duplicate", "unbound",
      "wrongPID", "unknown", "expired", "denied", "mixed", "error", "budget", "selected", "differentDisplay",
      "staleMirror", "bothStale", "measured"])
  @MainActor func hiddenDropdownTimeout(_ change: String) throws {
    let snapshot = TimeoutInventory.hiddenTimeout(change)
    let selected = try #require(change == "selected"
      ? TimeoutInventory.snapshot("actionable").items.last : snapshot.items.first)
    let owners: [String: Int32] = change == "unknown" ? [:] : ["example.slow": change == "wrongPID" ? 103 : 102]
    let displays = change == "differentDisplay" ? [TimeoutInventory.displays[0]] : TimeoutInventory.displays
    #expect(snapshot.layoutReadiness == .unavailable)
    #expect(NativeMenuBarController.coversDropdownTimeouts(snapshot, concealedSources: owners, displays: displays,
      selecting: selected) == ["single", "mirrored", "staleMirror", "bothStale"].contains(change))
  }

  @Test("All hidden copies must keep their native bindings across the activation scan",
    arguments: ["stable", "before", "after", "visible", "owner", "shift", "boundary", "extra",
      "staleMirror", "bothStale", "staleChanged"])
  @MainActor func hiddenTimeoutBindings(_ change: String) throws {
    let snapshot = TimeoutInventory.hiddenTimeout(change == "staleChanged" ? "bothStale" :
      (["staleMirror", "bothStale"].contains(change) ? change : ""))
    var before: [NativeMenuBarController.StatusWindow] = try #require(snapshot.statusWindows).map {
      (.init(id: $0.windowIdentifier, pid: $0.processIdentifier,
        bundle: $0.processIdentifier == 102 ? "example.slow" : "example.hidden"), $0.frame, $0.isOnscreen)
    }
    var after = before
    var boundary = TimeoutInventory.boundary
    switch change {
    case "before": before.removeLast()
    case "after": after.removeLast()
    case "visible": after[2].isOnscreen = true
    case "staleChanged": after[2].isOnscreen = false
    case "owner": before[1].binding = .init(id: 102, pid: 102, bundle: "example.other")
    case "shift": after[2].frame = .init(x: -1518, y: -1692, width: 32, height: 24)
    case "boundary": boundary = .init(x: -2200, y: 0, width: 3026, height: 37)
    case "extra": after.append((.init(id: 104, pid: 102, bundle: "example.slow"), before[2].frame, false))
    default: before.reverse()
    }
    #expect(NativeMenuBarController.hiddenTimeoutsMatch(snapshot, boundary: boundary,
      before: before, after: after) == ["stable", "staleMirror", "bothStale"].contains(change))
  }

  @Test("A clock rollback cannot make a complete inventory fresh")
  func clockRollback() {
    let snapshot = InventorySnapshot(capturedAt: Date().addingTimeInterval(60), permission: .granted,
      items: [], warnings: [], metrics: ScanMetrics(durationMilliseconds: 1,
        inspectedApplicationCount: 0, sourceItemCount: 0))
    #expect(snapshot.layoutReadiness == .unavailable)
  }

  @Test("An unresponsive app mirrored on another display leaves the healthy dropdown item available")
  func mirroredTimeout() {
    let snapshot = TimeoutInventory.snapshot("mirror")
    #expect(snapshot.layoutReadiness == .protectedTimeouts)
  }

  @Test("Only freshly located protected windows can stand in for timed-out owners",
    arguments: ["covered", "unavailable", "owner", "bundle", "geometry", "offscreen", "sibling", "duplicate",
      "mirrorWidth", "mirrorHidden", "mirrorUnknown", "missing", "denied", "unaccounted", "budget", "error",
      "actionable", "stale", "future"])
  func coverage(_ change: String) {
    let snapshot = TimeoutInventory.snapshot(change)
    #expect(snapshot.layoutReadiness == (change == "covered" ? .protectedTimeouts : .unavailable))
    #expect(snapshot.completeness == .incomplete)
  }

  @Test("Even a saved timed-out item must remain on the visible side of the separator")
  @MainActor func protectedBoundary() {
    let snapshot = TimeoutInventory.snapshot()
    let keys: Set<String> = ["example.hidden", "example.slow"]
    let safe = ItemFrame(x: 0, y: 0, width: 1728, height: 37)
    let unsafe = ItemFrame(x: 1070, y: 0, width: 18, height: 37)
    #expect(!NativeMenuBarController.canConceal(snapshot.items, allowedKeys: keys, boundary: unsafe, safeFrame: safe))
  }
}
