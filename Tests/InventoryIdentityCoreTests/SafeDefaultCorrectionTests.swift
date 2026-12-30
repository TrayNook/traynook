import Testing

@testable import InventoryIdentityCore

@Suite("Safe-default correction planning")
struct SafeDefaultCorrectionTests {
  private let identity = ProvisionalIdentityKey(bundleIdentifier: "example.target", discriminatorCandidate: "primary")

  private func item(x: Double, y: Double = 0, protected: Bool = false) -> ClassifiedSourceItem {
    let source = RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100,
      bundleIdentifier: identity.bundleIdentifier, applicationName: nil, role: "AXMenuBarItem",
      frame: .init(x: x, y: y, width: 24, height: 24), actions: ["AXPress"],
      metadata: .init(identifierCandidate: identity.discriminatorCandidate), observedOrder: 0)
    let item = IdentityAssessor().classify([source])[0]
    return protected ? ClassifiedSourceItem(observation: source, identity: item.identity, manageability: .protected) : item
  }

  private func plan(_ items: [ClassifiedSourceItem], launcherX: Double = 924) throws -> [PointerEventSpecification] {
    try PointerEventSpecification.dragToMenuBar(target: identity, in: items,
      boundaryFrame: .init(x: 900, y: 0, width: 24, height: 24),
      launcherFrame: .init(x: launcherX, y: 0, width: 24, height: 24),
      safeMenuBarFrame: .init(x: 700, y: 0, width: 300, height: 24), dragStepCount: 4)
  }

  @Test("Plans one Command-only drag with exactly one mouse-up")
  func plansCommandDrag() throws {
    let events = try plan([item(x: 800)])
    #expect(events.map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseDragged,
      .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
    #expect(events.first?.commandOnly == false)
    #expect(events.dropFirst().allSatisfy { $0.commandOnly })
    let draggedX = events.filter { $0.kind == .leftMouseDragged }.map(\.location.x)
    #expect(draggedX == draggedX.sorted())
  }

  @Test("Does not move a target already on the safe side")
  func acceptsAlreadySafeTarget() throws {
    #expect(try plan([item(x: 930)]).isEmpty)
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
