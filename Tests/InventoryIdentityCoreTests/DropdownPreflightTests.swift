import Foundation
import InventoryIdentityCore
import Testing

@Suite("Packaged dropdown test isolation")
struct DropdownPreflightTests {
  @Test("Check every original row, including siblings, even when another display is stable")
  func verifiesEachRow() {
    let a = StatusWindowIdentity(pid: 100, id: 1, display: 1)
    let b = StatusWindowIdentity(pid: 100, id: 2, display: 1)
    let c = StatusWindowIdentity(pid: 100, id: 3, display: 2)
    let d = StatusWindowIdentity(pid: 200, id: 4, display: 2)
    let before: [StatusWindowIdentity: CGFloat] = [a: 100, b: 140, c: 400, d: 440]
    #expect(verifiedDropdownWindowCount(before: before, after: [a: 60, b: 100, c: 400, d: 440]) == 4)
    #expect(verifiedDropdownWindowCount(before: before, after: [a: 140, b: 100, c: 400, d: 440]) == nil)
    #expect(verifiedDropdownWindowCount(before: before, after: [a: 100, b: 140, d: 440]) == nil)
  }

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
