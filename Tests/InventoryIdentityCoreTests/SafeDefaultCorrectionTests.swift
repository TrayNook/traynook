import Testing

@testable import InventoryIdentityCore

@Suite("Safe-default correction planning")
struct SafeDefaultCorrectionTests {
  private let planner = SafeDefaultCorrectionPlanner(dragStepCount: 4)
  private let identity = ProvisionalIdentityKey(bundleIdentifier: "example.target", discriminatorCandidate: "primary")

  private func item(x: Double, y: Double = 0, protected: Bool = false) -> ClassifiedSourceItem {
    TestInventory.item(identity.bundleIdentifier, id: identity.discriminatorCandidate, x: x, y: y, protected: protected)
  }

  private func plan(_ items: [ClassifiedSourceItem], launcherX: Double = 924) throws -> SafeDefaultCorrectionDisposition {
    try planner.plan(target: identity, in: items, boundaryFrame: .init(x: 900, y: 0, width: 24, height: 24),
      launcherFrame: .init(x: launcherX, y: 0, width: 24, height: 24),
      safeMenuBarFrame: .init(x: 700, y: 0, width: 300, height: 24))
  }

  @Test("Plans one Command-only drag with exactly one mouse-up")
  func plansCommandDrag() throws {
    guard case .move(let move) = try plan([item(x: 800)]) else {
      Issue.record("Expected a drag across the boundary")
      return
    }
    #expect(move.events.map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseDragged,
      .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
    #expect(move.events.first?.commandOnly == false)
    #expect(move.events.dropFirst().allSatisfy { $0.commandOnly })
    let draggedX = move.events.filter { $0.kind == .leftMouseDragged }.map(\.location.x)
    #expect(draggedX == draggedX.sorted())
  }

  @Test("Does not move a target already on the safe side")
  func acceptsAlreadySafeTarget() throws {
    #expect(try plan([item(x: 930)]) == .noMoveRequired)
  }

  @Test("Rejects ambiguous, protected, duplicate, and unsafe plans")
  func rejectsUnsafeTargets() {
    typealias Failure = SafeDefaultCorrectionPlanningError
    #expect(throws: Failure.targetNotUnique) { try plan([item(x: 800), item(x: 820)]) }
    #expect(throws: Failure.targetProtected) { try plan([item(x: 800, protected: true)]) }
    #expect(throws: Failure.launcherNotOnSafeSide) { try plan([item(x: 800)], launcherX: 850) }
    #expect(throws: Failure.targetOutsideBoundaryRow) { try plan([item(x: 800, y: 100)]) }
    #expect(throws: Failure.targetOutsideBoundaryRow) { try plan([item(x: 650)]) }
  }
}
