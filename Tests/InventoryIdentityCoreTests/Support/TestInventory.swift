import Foundation
import InventoryIdentityCore

enum TestInventory {
  static func item(_ bundle: String, pid: Int32 = 100, id: String? = nil, x: Double = 0, y: Double = 0,
    protected: Bool = false) -> ClassifiedSourceItem {
    let source = RawSourceItemObservation(runtimeID: "\(pid):0", processIdentifier: pid, bundleIdentifier: bundle,
      applicationName: "Fixture", role: "AXMenuBarItem", frame: .init(x: x, y: y, width: 24, height: 24),
      actions: ["AXPress"], metadata: .init(identifierCandidate: id), observedOrder: 0)
    let item = IdentityAssessor().classify([source])[0]
    guard protected else { return item }
    return ClassifiedSourceItem(observation: source, identity: item.identity, manageability: .protected)
  }

  static func snapshot(_ items: [ClassifiedSourceItem] = [], permission: AccessibilityPermissionStatus = .granted,
    complete: Bool = true) -> InventorySnapshot {
    InventorySnapshot(capturedAt: Date(timeIntervalSince1970: 0), permission: permission,
      completeness: complete ? .complete : .incomplete, items: items, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: items.count,
        incompleteApplicationCount: complete ? 0 : 1, cannotCompleteApplicationCount: complete ? 0 : 1,
        maximumApplicationScanMilliseconds: 5, messagingTimeoutMilliseconds: 200))
  }
}
