import Foundation
import InventoryIdentityCore
import Testing

@Suite("Packaged dropdown test isolation")
struct DropdownPreflightTests {
  private func scan(_ bundles: [String], complete: Bool = true, capturedAt: Date = Date()) -> InventorySnapshot {
    let items = IdentityAssessor().classify(bundles.enumerated().map { index, bundle in
      RawSourceItemObservation(runtimeID: "source:\(index)", processIdentifier: 101,
        bundleIdentifier: bundle, applicationName: nil, role: "AXMenuBarItem",
        frame: ItemFrame(x: Double(index * 24), y: 0, width: 24, height: 24), actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: index,
        isOnscreen: false, statusWindowIdentifier: UInt32(index + 1))
    })
    return InventorySnapshot(capturedAt: capturedAt, permission: .granted,
      completeness: complete ? .complete : .incomplete, items: items, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 1, inspectedApplicationCount: 1, sourceItemCount: items.count))
  }

  @Test("Apply must not discover a real item outside the supplied layout")
  func unrequestedSources() {
    let keys: Set<String> = ["example.fixture", "example.sentinel"]
    let fixtures = ["example.fixture", "example.sentinel", "com.apple.controlcenter"]
    #expect(dropdownLayoutCoversSources(scan(fixtures), allowedKeys: keys))
    let shared = scan(fixtures + ["example.real"])
    #expect(!dropdownLayoutCoversSources(shared, allowedKeys: keys))
    #expect(dropdownLayoutCoversSources(shared, allowedKeys: keys.union(["example.real"])))
  }

  @Test("A saved sibling does not authorize another, and coverage needs fresh complete inventory")
  func requiresExactKeys() throws {
    let siblings = scan(["example.real", "example.real"])
    let first = try #require(siblings.items.first?.identity.persistentKey)
    #expect(!dropdownLayoutCoversSources(siblings, allowedKeys: [first]))
    #expect(!dropdownLayoutCoversSources(scan([], complete: false), allowedKeys: []))
    #expect(!dropdownLayoutCoversSources(scan([], capturedAt: .distantPast), allowedKeys: []))
  }
}
