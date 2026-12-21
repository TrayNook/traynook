import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Native Menu Bar ordering")
@MainActor
struct MenuBarOrderTests {
  @Test("An interrupted move can place its selected source farther right before a verified neighbor")
  func retryToTheRight() throws {
    let move = try #require(NativeMenuBarController.nextMenuBarOrderMove(
      desired: ["left", "target", "right"], current: ["target", "left", "right"], allowing: .only(["target"])))
    #expect(move.source == "target")
    #expect(move.anchor == "right")
  }

  @Test("Restricted retries converge without touching fixed sources or starting an impossible reorder")
  func restrictedPermutations() {
    let desired = ["a", "b", "c", "d", "e"]
    func check(_ start: [String]) {
      for mask in 0..<(1 << desired.count) {
        let allowed = Set(desired.indices.filter { mask & (1 << $0) != 0 }.map { desired[$0] })
        let fixed = desired.filter { !allowed.contains($0) }
        // A drop needs an item on its right. A desired last item stuck
        // before a fixed source cannot reach the end with these moves.
        let reachable = start.filter { !allowed.contains($0) } == fixed
          && start.drop(while: { $0 != desired.last }).dropFirst().allSatisfy(allowed.contains)
        var current = start
        var moved = Set<String>()
        while let move = NativeMenuBarController.nextMenuBarOrderMove(
          desired: desired, current: current, allowing: .only(allowed)) {
          guard reachable, allowed.contains(move.source), moved.insert(move.source).inserted,
            let source = current.firstIndex(of: move.source) else {
            Issue.record("Unexpected drag from \(start) with \(allowed): \(move)")
            return
          }
          current.remove(at: source)
          guard let anchor = current.firstIndex(of: move.anchor) else {
            Issue.record("No distinct anchor")
            return
          }
          current.insert(move.source, at: anchor)
        }
        #expect(current == (reachable ? desired : start))
      }
    }
    func visit(_ prefix: [String]) {
      if prefix.count == desired.count { check(prefix); return }
      for key in desired where !prefix.contains(key) { visit(prefix + [key]) }
    }
    visit([])
  }

  @Test("Resuming concealment after discovery never drags Menu Bar sources or replays stale order")
  func resumePreservesNativeOrder() async throws {
    let saved = SavedLayout(items: [
      SavedItem(id: "example.right"), SavedItem(id: "example.hidden", placement: .dropdown),
      SavedItem(id: "example.left"), SavedItem(id: "example.sentinel", placement: .alwaysHidden),
    ])
    let inventory = InventoryIndex([item("new", x: 100), item("left", x: 150), item("right", x: 200)])
    let layout = inventory.reconciling(saved, known: Set(saved.items.map(\.id)))
    let plan = AppModel.LayoutMovePlan(layout, menuBarMoves: .only([]))
    // The new item is on the wrong side of a compact separator. The other
    // two are already visible in a different order than the saved layout.
    let native = ["example.new", "example.left", "example.right"]
    var dragged: [String] = []
    var concealed = false
    _ = try await AppModel.applyPlacementsWithFallback(plan.placements, move: { saved in
      if saved.placement == .menuBar && saved.id != "example.new" { return false }
      dragged.append(saved.id)
      return true
    }, refresh: {}, repairBoundary: {}, conceal: { concealed = true }, reorder: {
      guard plan.reorder else { return }
      let desired = layout.items.filter { $0.placement == .menuBar }.map(\.id)
      if let move = NativeMenuBarController.nextMenuBarOrderMove(desired: desired, current: native) {
        dragged.append(move.source)
      }
    })
    #expect(concealed)
    #expect(dragged == ["example.hidden", "example.sentinel"])
    #expect(plan.fixedVisible == Set(native))
    #expect(!plan.reorder)
    let explicit = AppModel.LayoutMovePlan(layout, menuBarMoves: .savedOrder)
    #expect(explicit.fixedVisible.isEmpty)
    #expect(explicit.reorder)
    #expect(explicit.placements.map(\.id) == [
      "example.hidden", "example.sentinel", "example.right", "example.left", "example.new",
    ])
  }

  @Test("Clipped recovery covers saved and explicitly requested Menu Bar placements only")
  func clippedRecoveryScope() {
    var layout = SavedLayout(items: [
      SavedItem(id: "example.saved"), SavedItem(id: "example.retry"), SavedItem(id: "example.discovered"),
      SavedItem(id: "example.hidden", placement: .alwaysHidden),
    ])
    func plan(_ moves: MenuBarMoves) -> AppModel.LayoutMovePlan {
      AppModel.LayoutMovePlan(layout, menuBarMoves: moves, savedMenuBarKeys: ["example.saved", "example.hidden"])
    }
    #expect(plan(.only([])).restoringClipped == ["example.saved"])
    #expect(plan(.only(["example.retry"])).restoringClipped == ["example.saved", "example.retry"])
    #expect(plan(.savedOrder).restoringClipped == ["example.saved", "example.retry", "example.discovered"])
    layout.restoreAll()
    #expect(plan(.savedOrder).restoringClipped.isEmpty)
  }

  @Test("A placement retry cannot reorder unrelated visible sources")
  func onlyRequestedSourcesCanMove() {
    let layout = SavedLayout(items: ["example.first", "example.second", "example.target"].map { SavedItem(id: $0) })
    let moves = MenuBarMoves.only(["example.target"])
    let plan = AppModel.LayoutMovePlan(layout, menuBarMoves: moves)
    #expect(plan.placements.map(\.id) == ["example.target"])
    #expect(plan.fixedVisible == ["example.first", "example.second"])
    let desired = layout.items.map(\.id)
    #expect(NativeMenuBarController.nextMenuBarOrderMove(desired: desired,
      current: ["example.second", "example.first", "example.target"], allowing: moves) == nil)
    #expect(NativeMenuBarController.nextMenuBarOrderMove(desired: desired,
      current: ["example.target", "example.first", "example.second"], allowing: moves) == nil)
    let reversed = Array(desired.reversed())
    #expect(NativeMenuBarController.nextMenuBarOrderMove(desired: reversed,
      current: desired, allowing: moves) == nil)
    let move = NativeMenuBarController.nextMenuBarOrderMove(
      desired: ["example.target", "example.first", "example.second"], current: desired, allowing: moves)
    #expect(move?.source == "example.target")
    #expect(move?.anchor == "example.first")
  }

  @Test("A reversed pair moves the desired left source before the current left source")
  func reversesPair() throws {
    let move = try #require(NativeMenuBarController.nextMenuBarOrderMove(
      desired: ["broglow", "tunnelblick"], current: ["tunnelblick", "broglow"]))
    #expect(move.source == "broglow")
    #expect(move.anchor == "tunnelblick")
    let reverse = try #require(NativeMenuBarController.nextMenuBarOrderMove(
      desired: ["tunnelblick", "broglow"], current: ["broglow", "tunnelblick"]))
    #expect(reverse.source == "tunnelblick")
    #expect(reverse.anchor == "broglow")
  }

  @Test("Each insertion fixes the first mismatch while retaining unrelated sources")
  func preservesUnrelatedOrder() throws {
    let desired = ["third", "second", "first"]
    var native = ["first", "protected-left", "second", "protected-right", "third"]
    for _ in 0..<desired.count {
      let manageable = native.filter { desired.contains($0) }
      guard let move = NativeMenuBarController.nextMenuBarOrderMove(desired: desired, current: manageable)
      else { break }
      native.removeAll { $0 == move.source }
      let anchor = try #require(native.firstIndex(of: move.anchor))
      native.insert(move.source, at: anchor)
    }
    #expect(native.filter { desired.contains($0) } == desired)
    #expect(native.filter { !desired.contains($0) } == ["protected-left", "protected-right"])
  }

  @Test("Settled, empty, missing, extra, and duplicate identities do not produce a move")
  func rejectsInvalidPermutations() {
    for (desired, current) in [
      ([String](), [String]()),
      (["first"], ["first"]),
      (["first", "second"], ["first", "second"]),
      (["first", "second"], ["first"]),
      (["first"], ["first", "second"]),
      (["first", "second"], ["first", "other"]),
      (["first", "first"], ["first", "second"]),
      (["first", "second"], ["first", "first"]),
    ] {
      #expect(NativeMenuBarController.nextMenuBarOrderMove(desired: desired, current: current) == nil)
    }
  }

  @Test("Clipped sources are omitted while the visible pair retains its requested order")
  func omitsKnownClippedSources() throws {
    let items = [
      item("clipped", x: 20, onscreen: false),
      item("broglow", x: 150),
      item("offscreen", x: -100, onscreen: false),
      item("tunnelblick", x: 100),
      item("under-camera", x: 210),
    ]
    let visible = try #require(NativeMenuBarController.visibleMenuBarOrderKeys(items,
      boundary: ItemFrame(x: 50, y: 0, width: 2, height: 24),
      safeFrame: ItemFrame(x: 80, y: 0, width: 420, height: 24),
      displayFrame: ItemFrame(x: 0, y: 0, width: 500, height: 24),
      occlusionFrame: ItemFrame(x: 200, y: 0, width: 40, height: 24)))
    #expect(visible == ["example.broglow", "example.tunnelblick"])
    let desired = items.compactMap(\.identity.persistentKey).filter { visible.contains($0) }
    let move = try #require(NativeMenuBarController.nextMenuBarOrderMove(
      desired: desired, current: ["example.tunnelblick", "example.broglow"]))
    #expect(move.source == "example.broglow")
    #expect(move.anchor == "example.tunnelblick")
  }

  @Test("Unknown geometry or a visible source outside the safe row cannot be silently omitted")
  func rejectsUnsafeOmissions() {
    let boundary = ItemFrame(x: 50, y: 0, width: 2, height: 24)
    let safe = ItemFrame(x: 80, y: 0, width: 420, height: 24)
    let display = ItemFrame(x: 0, y: 0, width: 500, height: 24)
    for unsafe in [item("unknown", x: 20, onscreen: nil),
      item("visible-behind", x: 20), item("other-row", x: 100, y: 50),
      item("missing-frame", x: 100, width: 0)] {
      #expect(NativeMenuBarController.visibleMenuBarOrderKeys([unsafe], boundary: boundary,
        safeFrame: safe, displayFrame: display) == nil)
    }
  }

  private func item(_ name: String, x: Double, y: Double = 0, width: Double = 24,
    onscreen: Bool? = true) -> ClassifiedSourceItem {
    IdentityAssessor().classify([
      RawSourceItemObservation(runtimeID: name, processIdentifier: 100,
        bundleIdentifier: "example.\(name)", applicationName: name, role: "AXMenuBarItem",
        frame: ItemFrame(x: x, y: y, width: width, height: 24), actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: onscreen),
    ])[0]
  }
}
