import InventoryIdentityCore
import Testing

@testable import TrayNook

extension AppModel.PreparedInventory {
  init(observed: [ClassifiedSourceItem], statusWindows: [StatusWindowState]?, changes: [AppModel.KeyedChange],
    known: Set<String>, hidden: Set<String>, observedDisplay: UInt32? = nil) {
    self.init(index: InventoryIndex(observed), statusWindows: statusWindows, changes: changes,
      known: known, hidden: hidden, observedDisplay: observedDisplay)
  }
}

struct InventoryIndexTests {
  @Test("An optimistic placement can be confirmed or rolled back without overwriting the scan baseline")
  func reuseAfterPlacement() {
    let source = item("example.source")
    let moved = item("example.source", pid: 11)
    let accepted = InventoryIndex([source])
    let displayed = InventoryIndex([moved])
    #expect(accepted.matching([source], displayed: accepted) === accepted)
    #expect(accepted.matching([source], displayed: displayed) === accepted)
    #expect(accepted.matching([moved], displayed: displayed) === displayed)
    #expect(accepted["example.source"] == source)
    let replaced = item("example.source", pid: 12)
    #expect(accepted.matching([replaced], displayed: displayed)["example.source"] == replaced)
  }

  @Test("Duplicate keys stay ambiguous even when a third matching item appears")
  func duplicateKeys() {
    let first = item("example.first")
    let second = item("example.second")
    let index = InventoryIndex([first, second, first, first])
    #expect(index["example.first"] == nil)
    #expect(index.isUnresolved("example.first", bundle: "example.first"))
    #expect(index["example.second"] == second)
    #expect(!index.isUnresolved("example.absent", bundle: "example.absent"))
  }

  @Test("Unidentified siblings block closed-app edits without blocking a unique live match")
  func unresolvedBundle() {
    let live = item("example.source")
    let unknown = ClassifiedSourceItem(observation: live.observation,
      identity: IdentityAssessment(status: .ambiguous, provisionalKey: nil),
      manageability: live.manageability)
    let index = InventoryIndex([live, unknown])
    #expect(index["example.source"] == live)
    #expect(index.isUnresolved("example.source#w0", bundle: "example.source"))
    #expect(!index.isUnresolved("example.other", bundle: "example.other"))
  }

  @Test("Only changed process owners invalidate icons, including launches and exits")
  func changedOwners() {
    let unchanged = item("example.same")
    let previous = InventoryIndex([unchanged, item("example.restart"), item("example.exit")])
    let current = InventoryIndex([item("example.start"), item("example.restart", pid: 11), unchanged])
    #expect(current.changedOwners(since: previous) == ["example.start", "example.restart", "example.exit"])
    #expect(previous.changedOwners(since: previous).isEmpty)
  }

  @Test("Reconciliation preserves saved homes and order, drops stale system rows and appends each new key once")
  func reconcileLayout() {
    let saved = SavedLayout(rowCapacity: 7, items: [
      SavedItem(id: "example.closed", placement: .alwaysHidden),
      SavedItem(id: "com.apple.transient"),
      SavedItem(id: "example.live", placement: .dropdown),
    ])
    let next = InventoryIndex([item("example.new"), item("example.live"), item("example.new"),
      item("com.apple.clock"), item("example.last")])
    let expected = SavedLayout(rowCapacity: 7, items: [
      saved.items[0], saved.items[2], SavedItem(id: "example.new"),
      SavedItem(id: "com.apple.clock"), SavedItem(id: "example.last"),
    ])
    #expect(next.reconciling(saved, known: Set(saved.items.map(\.id))) == expected)
    #expect(next.reconciling(expected, known: Set(expected.items.map(\.id))) == expected)
  }

  @Test("Windows alone cannot add layout entries or erase a saved system item during AX discovery")
  func unverifiedLayout() {
    let system = "com.apple.controlcenter"
    let saved = SavedLayout(items: [SavedItem(id: "example.closed", placement: .dropdown),
      SavedItem(id: system), SavedItem(id: "example.other", placement: .alwaysHidden)])
    let windows = [system, "example.starting"].enumerated().map { index, bundle in
      RawSourceItemObservation(runtimeID: "\(index + 10):window:1", processIdentifier: Int32(index + 10),
        bundleIdentifier: bundle, applicationName: nil, role: "UnverifiedStatusWindow",
        frame: ItemFrame(x: Double(300 + 24 * index), y: 0, width: 24, height: 24), actions: [],
        metadata: LiveAccessibilityMetadata(), observedOrder: index, isOnscreen: true,
        statusWindowIdentifier: UInt32(index + 1))
    }
    let index = InventoryIndex(IdentityAssessor().classify(windows))
    #expect(index.reconciling(saved, known: Set(saved.items.map(\.id))) == saved)
    #expect(index["example.starting"] == nil)
    #expect(index.isUnresolved("example.starting", bundle: "example.starting"))
  }

  private func item(_ bundle: String, pid: Int32 = 10) -> ClassifiedSourceItem {
    let observation = RawSourceItemObservation(runtimeID: bundle, processIdentifier: pid,
      bundleIdentifier: bundle, applicationName: nil, role: "AXMenuBarItem", frame: nil,
      actions: [], metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    return IdentityAssessor().classify([observation])[0]
  }
}
