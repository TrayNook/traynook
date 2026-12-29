import ApplicationServices
import InventoryIdentityCore
import Testing
@testable import TrayNook

enum TimeoutInventory {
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
