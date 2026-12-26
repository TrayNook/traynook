import Testing

@testable import InventoryIdentityCore

@Suite("Complete inventory snapshot tracking")
struct CompleteSnapshotChangeTrackerTests {
  @Test("An incomplete sample cannot replace the last complete baseline")
  func incompleteSampleDoesNotCreateFalseChanges() {
    checkBaseline(after: TestInventory.snapshot(complete: false))
  }

  @Test("A denied sample cannot replace the last complete baseline")
  func deniedSampleDoesNotCreateFalseChanges() {
    checkBaseline(after: TestInventory.snapshot(permission: .denied, complete: false))
  }

  private func checkBaseline(after invalid: InventorySnapshot) {
    let valid = TestInventory.snapshot([TestInventory.item("example.complete", id: "primary")])
    var tracker = CompleteSnapshotChangeTracker()
    #expect(tracker.changes(for: valid).isEmpty)
    #expect(tracker.changes(for: invalid).isEmpty)
    #expect(tracker.changes(for: valid).isEmpty)
    #expect(tracker.changes(for: TestInventory.snapshot()).map(\.kind) == [.removed])
  }
}
