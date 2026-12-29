import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

@MainActor
@Test("Only overlapping reorder targets defer full row verification while macOS animates the drop")
func reorderAnimationHint() {
  let source = NativeMenuBarController.StatusWindowBinding(id: 1, pid: 100, bundle: "example.source")
  let anchor = NativeMenuBarController.StatusWindowBinding(id: 2, pid: 200, bundle: "example.anchor")
  let moved = WindowMetadata(id: 1, pid: 100, frame: CGRect(x: 100, y: 0, width: 36, height: 24), isVisible: true)
  func other(_ x: CGFloat, pid: Int32 = 200, visible: Bool = true) -> WindowMetadata {
    WindowMetadata(id: 2, pid: pid, frame: CGRect(x: x, y: 0, width: 18, height: 24), isVisible: visible)
  }
  func animating(_ sample: [WindowMetadata]) -> Bool {
    NativeMenuBarController.reorderIsAnimating(source: source, anchor: anchor, windows: sample)
  }
  #expect(animating([other(107), moved]))
  #expect(animating([moved, other(135)]))
  #expect(!animating([moved, other(136)]))
  #expect(!animating([moved, other(82)]))
  #expect(!animating([moved]))
  #expect(!animating([moved, other(107, pid: 300)]))
  #expect(!animating([moved, other(107, visible: false)]))
}

@MainActor
@Test("A rightward reorder waits for the crossed icon after the anchor has settled")
func rightwardReorderAnimation() {
  typealias Binding = NativeMenuBarController.StatusWindowBinding
  let source = Binding(id: 1, pid: 100, bundle: "example.source")
  let anchor = Binding(id: 2, pid: 200, bundle: "example.anchor")
  let crossed = Binding(id: 3, pid: 300, bundle: "example.crossed")
  func window(_ binding: Binding, _ x: CGFloat, visible: Bool = true) -> WindowMetadata {
    WindowMetadata(id: binding.id, pid: binding.pid,
      frame: CGRect(x: x, y: 0, width: 20, height: 24), isVisible: visible)
  }
  func animating(_ neighbour: WindowMetadata?) -> Bool {
    let windows = [window(anchor, 140), neighbour, window(source, 120)].compactMap { $0 }
    return NativeMenuBarController.reorderIsAnimating(source: source, anchor: anchor,
      crossed: crossed, windows: windows)
  }
  #expect(animating(window(crossed, 120)))
  #expect(animating(window(crossed, 101)))
  #expect(!animating(window(crossed, 100)))
  #expect(!animating(window(crossed, 120, visible: false)))
  #expect(!animating(window(Binding(id: 3, pid: 301, bundle: "other"), 120)))
  #expect(!animating(nil))
}

@MainActor
@Test("Two Accessibility siblings must not share one window in a native reorder")
func rejectsSharedReorderWindow() throws {
  let items = IdentityAssessor().classify(["left", "right"].enumerated().map { index, key in
    RawSourceItemObservation(runtimeID: key, processIdentifier: 101, bundleIdentifier: "example.siblings",
      applicationName: nil, role: "AXMenuBarItem",
      frame: ItemFrame(x: Double(100 + index * 24), y: 0, width: 24, height: 24),
      actions: ["AXPress"], metadata: LiveAccessibilityMetadata(identifierCandidate: key),
      observedOrder: index, isOnscreen: true)
  })
  let keys = Set(items.compactMap(\.identity.persistentKey))
  try #require(keys.count == 2)
  let snapshot = NativeMenuBarController.ReorderWindowSnapshot(
    row: ItemFrame(x: 0, y: 0, width: 500, height: 24)) {
      [(.init(id: 7, pid: 101, bundle: "example.siblings"), ItemFrame(x: 100, y: 0, width: 48, height: 24), true)]
    }
  #expect(snapshot.bindings(for: items, visibleKeys: keys) == nil)
}

@MainActor
@Test("Reorder binds an entire row from one read and rejects a replacement in the next phase")
func reorderReadbackUsesOneSnapshot() throws {
  let row = ItemFrame(x: 0, y: 0, width: 1200, height: 24)
  let observations = (1...12).map { index in
    RawSourceItemObservation(runtimeID: "100:\(index)", processIdentifier: 100,
      bundleIdentifier: "example.siblings", applicationName: "Siblings", role: "AXMenuBarItem",
      frame: ItemFrame(x: Double(index * 30), y: 0, width: 24, height: 24),
      actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
      isOnscreen: true, statusWindowIdentifier: UInt32(index))
  }
  let items = IdentityAssessor().classify(observations)
  let visibleKeys = Set(items.compactMap(\.identity.persistentKey))
  #expect(visibleKeys.count == observations.count)
  let windows: [NativeMenuBarController.StatusWindow] = try observations.map { observation in
    (.init(id: try #require(observation.statusWindowIdentifier), pid: observation.processIdentifier,
      bundle: observation.bundleIdentifier), try #require(observation.frame), true)
  }
  var reads = 0
  let before = NativeMenuBarController.ReorderWindowSnapshot(row: row) {
    reads += 1
    return windows
  }
  #expect(before.bindings(for: items, visibleKeys: visibleKeys)?.count == windows.count)
  #expect(reads == 1)
  let after = NativeMenuBarController.ReorderWindowSnapshot(row: row) {
    reads += 1
    var current = windows
    current[0].binding = .init(id: 1000, pid: 100, bundle: "example.siblings")
    return current
  }
  #expect(after.rowBindings != before.rowBindings)
  #expect(after.bindings(for: items, visibleKeys: visibleKeys) == nil)
  #expect(reads == 2)
}

@Suite("Menu Bar reorder application", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct MenuBarReorderTests {
  @Test("Undo can restore a forgotten app and Redo can forget it again")
  func undoForget() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let original = model.layout.items
    model.undoManager.beginUndoGrouping()
    model.forget(Fixture.missing)
    model.undoManager.endUndoGrouping()
    model.setRowCapacity(8)
    model.undoManager.undo()
    #expect(model.layout.items == original)
    #expect(model.layout.rowCapacity == 8)
    model.undoManager.redo()
    #expect(model.layout.items == original.filter { $0.id != Fixture.missing })
    #expect(try fixture.store.load() == model.layout)
  }

  @Test("Undo and Redo of a reorder never enlist a new or previously offline icon",
    arguments: [false, true])
  func undoKeepsNativeScope(returning: Bool) async throws {
    let arrival = returning ? Fixture.missing : "example.new"
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.undoManager.beginUndoGrouping()
    model.setOrder([Fixture.tunnelblick, Fixture.broglow], undoable: true)
    model.undoManager.endUndoGrouping()
    await fixture.settle()
    let observation = RawSourceItemObservation(runtimeID: "new", processIdentifier: 901,
      bundleIdentifier: arrival, applicationName: nil, role: "AXMenuBarItem",
      frame: ItemFrame(x: 100, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    model.items += IdentityAssessor().classify([observation])
    model.layout = InventoryIndex(model.items).reconciling(model.layout, known: Set(model.layout.items.map(\.id)))
    model.undoManager.undo()
    await fixture.settle()
    #expect(model.layout.items.contains { $0.id == arrival })
    model.undoManager.redo()
    await fixture.settle()
    #expect(fixture.recorder.requests == [
      [Fixture.tunnelblick, Fixture.broglow], [Fixture.broglow, Fixture.tunnelblick],
      [Fixture.tunnelblick, Fixture.broglow],
    ])
    #expect(try fixture.store.load() == model.layout)
  }

  @Test("Undo and Redo keep later capacity and inventory changes")
  func undoPreservesReconciliation() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.undoManager.beginUndoGrouping()
    model.setPlacement(Fixture.missing, .dropdown)
    model.undoManager.endUndoGrouping()
    // A later poll drops a transient system item and appends a new source.
    let newSource = RawSourceItemObservation(runtimeID: "new", processIdentifier: 901,
      bundleIdentifier: "example.new", applicationName: nil, role: "AXMenuBarItem",
      frame: nil, actions: [], metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    let index = InventoryIndex(IdentityAssessor().classify([newSource]))
    model.layout = index.reconciling(model.layout, known: Set(model.layout.items.map(\.id)))
    model.setRowCapacity(17)
    let edited = model.layout
    model.undoManager.undo()
    #expect(model.layout.rowCapacity == 17)
    #expect(model.layout.items.last?.id == "example.new")
    #expect(!model.layout.items.contains { $0.id == Fixture.protected })
    #expect(model.layout.items.first { $0.id == Fixture.missing }?.placement == .menuBar)
    #expect(try fixture.store.load() == model.layout)
    model.undoManager.redo()
    #expect(model.layout == edited)
    #expect(try fixture.store.load() == edited)
    #expect(fixture.recorder.requests.isEmpty && !model.busy)
  }

  @Test("Closing Settings immediately after a preview drop preserves the saved order")
  func dropSurvivesSettingsClose() async throws {
    let fixture = try Fixture()
    defer { fixture.recorder.release(); fixture.close() }
    let model = fixture.model
    let drag = PreviewDragSession()
    fixture.recorder.holdNextRequest = true
    try #require(drag.begin(Fixture.tunnelblick, layout: model.layout) { key, placement, anchor in
      model.commitPreviewMove(key, to: placement, before: anchor)
    })
    drag.move(to: .menuBar, before: Fixture.broglow)
    model.undoManager.beginUndoGrouping()
    let dropped = drag.drop()
    drag.cancel() // LayoutPreviewView.onDisappear when Settings closes.
    model.undoManager.endUndoGrouping()
    try #require(dropped)

    let expected = [Fixture.tunnelblick, Fixture.broglow]
    #expect(try fixture.store.load().items.prefix(2).map(\.id) == expected)
    await fixture.waitForRequestCount(1)
    #expect(model.busy)
    fixture.recorder.release()
    await fixture.settle()
    #expect(fixture.recorder.requests == [expected])
    #expect(try fixture.store.load() == model.layout)
  }

  @Test("A preview reorder applies native order, including Undo and Redo")
  func previewAppliesOrder() async throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let original = model.layout
    model.undoManager.beginUndoGrouping()
    #expect(model.commitPreviewMove(Fixture.tunnelblick, to: .menuBar, before: Fixture.broglow))
    model.undoManager.endUndoGrouping()
    await fixture.settle()
    #expect(fixture.recorder.requests == [[Fixture.tunnelblick, Fixture.broglow]])
    #expect(try fixture.store.load() == model.layout)
    #expect(model.undoManager.canUndo)

    model.undoManager.undo()
    await fixture.settle()
    #expect(model.layout == original)
    #expect(fixture.recorder.requests == [
      [Fixture.tunnelblick, Fixture.broglow], [Fixture.broglow, Fixture.tunnelblick],
    ])
    #expect(model.undoManager.canRedo)
    model.undoManager.redo()
    await fixture.settle()
    #expect(fixture.recorder.requests == [
      [Fixture.tunnelblick, Fixture.broglow], [Fixture.broglow, Fixture.tunnelblick],
      [Fixture.tunnelblick, Fixture.broglow],
    ])
    #expect(try fixture.store.load() == model.layout)
    #expect(fixture.recorder.reveals == 0)
  }

  @Test("Detail dragging applies native order only after the completed drop")
  func detailDropAppliesOrder() async throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let original = model.layout
    let session = DetailReorderSession()
    let lane = original.items.filter { [Fixture.broglow, Fixture.tunnelblick].contains($0.id) }
    #expect(session.begin(Fixture.broglow, layout: original, lane: lane,
      rowHeights: [:], rowSpacing: 8) { model.setOrder($0, undoable: true) })
    session.update(translation: 31)
    #expect(model.layout == original)
    #expect(fixture.recorder.requests.isEmpty)
    model.undoManager.beginUndoGrouping()
    session.finish(currentLayout: model.layout)
    model.undoManager.endUndoGrouping()
    await fixture.settle()
    #expect(fixture.recorder.requests == [[Fixture.tunnelblick, Fixture.broglow]])
    #expect(try fixture.store.load() == model.layout)
    #expect(model.undoManager.canUndo)
    model.undoManager.undo()
    await fixture.settle()
    #expect(model.layout == original)
    #expect(fixture.recorder.requests.last == [Fixture.broglow, Fixture.tunnelblick])
    #expect(fixture.recorder.reveals == 0)
  }

  @Test("No-op, Dropdown-only, missing, and protected edits do not request native order")
  func irrelevantEditsDoNotMoveSources() async throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let original = model.layout
    model.undoManager.beginUndoGrouping()
    #expect(model.commitPreviewMove(Fixture.broglow, to: .menuBar, before: Fixture.tunnelblick))
    model.setOrder([Fixture.broglow, Fixture.tunnelblick], undoable: true)
    model.undoManager.endUndoGrouping()
    #expect(model.layout == original)
    model.undoManager.beginUndoGrouping()
    defer { model.undoManager.endUndoGrouping() }
    #expect(!model.commitPreviewMove(Fixture.missing, to: .menuBar, before: Fixture.broglow))
    #expect(!model.commitPreviewMove(Fixture.protected, to: .menuBar, before: Fixture.broglow))
    #expect(model.commitPreviewMove(Fixture.dropdownFirst, to: .dropdown))
    model.setOrder([Fixture.dropdownFirst, Fixture.dropdownSecond], undoable: true)
    model.setOrder([Fixture.protected, Fixture.missing], undoable: true)
    await fixture.settle()
    #expect(fixture.recorder.requests.isEmpty)
    #expect(!model.busy)
  }

  @Test("Native failure retains the requested saved order and keeps other items concealed")
  func failedNativeOrderRetainsDesiredLayout() async throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    fixture.recorder.failure = AppError.message("fixture native order failure")
    let model = fixture.model
    model.undoManager.beginUndoGrouping()
    model.setOrder([Fixture.tunnelblick, Fixture.broglow], undoable: true)
    model.undoManager.endUndoGrouping()
    await fixture.settle()
    #expect(fixture.recorder.requests == [[Fixture.tunnelblick, Fixture.broglow]])
    #expect(model.layout.items.filter { [Fixture.broglow, Fixture.tunnelblick].contains($0.id) }.map(\.id)
      == [Fixture.tunnelblick, Fixture.broglow])
    #expect(try fixture.store.load() == model.layout)
    #expect(model.message == "fixture native order failure")
    #expect(fixture.recorder.reveals == 0)
    #expect(!model.busy)
  }

  @Test("Restore All orders the merged lanes, and only a current Redo replays that order",
    arguments: [false, true])
  func restoreAllAndRedoOrder(externalReveal: Bool) async throws {
    let fixture = try Fixture(restoreLayout: true)
    defer { fixture.recorder.release(); fixture.close() }
    let model = fixture.model
    let original = model.layout
    let merged = [Fixture.broglow, Fixture.tunnelblick, Fixture.dropdownFirst, Fixture.dropdownSecond]
    fixture.recorder.holdNextRequest = true
    model.undoManager.beginUndoGrouping()
    model.restoreAll()
    model.undoManager.endUndoGrouping()
    await fixture.waitForRequestCount(1)
    #expect(fixture.recorder.requests == [merged])
    #expect(model.layout.items.map(\.id) == [
      Fixture.broglow, Fixture.tunnelblick, Fixture.missing, Fixture.protected,
      Fixture.dropdownFirst, Fixture.dropdownSecond,
    ])
    #expect(model.layout.items.allSatisfy { $0.placement == .menuBar })
    #expect(try fixture.store.load() == model.layout)

    model.undoManager.undo()
    #expect(model.layout == original)
    #expect(try fixture.store.load() == original)
    model.undoManager.redo()
    #expect(model.pendingMenuBarOrder?.compactMap(\.identity.persistentKey) == merged)
    if externalReveal { fixture.notifyExternalReveal() }
    fixture.recorder.release()
    await fixture.settle()
    #expect(fixture.recorder.requests == (externalReveal ? [merged] : [merged, merged]))
    #expect(model.pendingMenuBarOrder == nil)
    #expect(model.layout.items.allSatisfy { $0.placement == .menuBar })
    #expect(try fixture.store.load() == model.layout)
    #expect(!model.concealed)
  }

  @Test("Restore All stays revealed and keeps saved placements when ordering is deferred")
  func restoreAllRetainsPlacementOnNativeFailure() async throws {
    let fixture = try Fixture(restoreLayout: true)
    defer { fixture.close() }
    let model = fixture.model
    fixture.recorder.failure = NativeMenuActionError.inputNotIdle
    model.undoManager.beginUndoGrouping()
    model.restoreAll()
    model.undoManager.endUndoGrouping()
    await fixture.settle()
    #expect(fixture.recorder.requests == [[
      Fixture.broglow, Fixture.tunnelblick, Fixture.dropdownFirst, Fixture.dropdownSecond,
    ]])
    #expect(model.layout.items.allSatisfy { $0.placement == .menuBar })
    #expect(try fixture.store.load() == model.layout)
    #expect(model.message == NativeMenuActionError.inputNotIdle.localizedDescription)
    #expect(!model.concealed)
  }

  @Test("Undo during a protected timeout waits for the same visible windows",
    arguments: ["stable", "replaced", "clipped", "reveal", "switch"])
  func undoDuringTimeout(_ scenario: String) async throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let keys = [Fixture.broglow, Fixture.tunnelblick]
    func peers(_ window: UInt32) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify(keys.enumerated().map { index, key in
        RawSourceItemObservation(runtimeID: "peer:\(index)", processIdentifier: Int32(100 + index),
          bundleIdentifier: key, applicationName: nil, role: "AXMenuBarItem",
          frame: ItemFrame(x: 1200 + Double(index * 24), y: 0, width: 24, height: 24),
          actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
          isOnscreen: true, statusWindowIdentifier: index == 0 ? window : 20)
      })
    }
    model.items = peers(10)
    model.layout.items.removeAll { $0.id == Fixture.protected }
    let original = model.layout
    let reordered = Array(keys.reversed())
    model.undoManager.beginUndoGrouping()
    model.setOrder(reordered, undoable: true)
    model.undoManager.endUndoGrouping()
    await fixture.settle()
    model.concealed = true
    try #require(model.acceptScanStatus(TimeoutInventory.snapshot()))
    model.undoManager.undo()
    #expect(try fixture.store.load() == original)
    #expect(model.pendingMenuBarOrder?.compactMap(\.identity.persistentKey) == keys)
    #expect(!model.busy && fixture.recorder.requests == [reordered])
    if scenario == "reveal" { fixture.notifyExternalReveal() }
    if scenario == "switch" { model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue) }
    let current = peers(scenario == "replaced" ? 11 : 10)
    let visible = scenario != "clipped"
    let states = Dictionary(uniqueKeysWithValues: current.map {
      ($0.observation.runtimeID, NativeMenuBarController.ItemInspection(
        behindBoundary: false, isClipped: !visible, isVerifiedVisible: visible))
    })
    model.scanComplete = true
    model.applyInventory(.init(observed: current, statusWindows: nil, changes: [],
      known: Set(original.items.map(\.id)), hidden: original.hiddenKeys),
      inspection: .init(setupMessage: nil, items: states))
    await fixture.settle()
    #expect(fixture.recorder.requests == (scenario == "stable" ? [reordered, keys] : [reordered]))
    #expect(model.pendingMenuBarOrder == nil && model.layout == original)
  }

  @Test("Undo during a native move applies the restored order after the in-flight request")
  func undoQueuesLatestOrder() async throws {
    let fixture = try Fixture()
    defer { fixture.recorder.release(); fixture.close() }
    let model = fixture.model
    let original = model.layout
    fixture.recorder.holdNextRequest = true
    model.undoManager.beginUndoGrouping()
    model.setOrder([Fixture.tunnelblick, Fixture.broglow], undoable: true)
    model.undoManager.endUndoGrouping()
    await fixture.waitForRequestCount(1)
    #expect(model.busy)
    model.undoManager.undo()
    #expect(model.layout == original)
    #expect(fixture.recorder.requests == [[Fixture.tunnelblick, Fixture.broglow]])
    fixture.recorder.release()
    await fixture.settle()
    #expect(fixture.recorder.requests == [
      [Fixture.tunnelblick, Fixture.broglow], [Fixture.broglow, Fixture.tunnelblick],
    ])
    #expect(try fixture.store.load() == original)
    #expect(fixture.recorder.reveals == 0)
  }

  @Test("A late reorder error cannot replace the user's decision to show items", arguments: [false, true])
  func stoppedReorderFeedback(external: Bool) async throws {
    let fixture = try Fixture()
    defer { fixture.recorder.release(); fixture.close() }
    let model = fixture.model
    fixture.recorder.holdNextRequest = true
    fixture.recorder.failure = NativeMenuActionError.inventoryUnavailable
    model.undoManager.beginUndoGrouping()
    model.setOrder([Fixture.tunnelblick, Fixture.broglow], undoable: true)
    model.undoManager.endUndoGrouping()
    await fixture.waitForRequestCount(1)
    if external { fixture.notifyExternalReveal() }
    else { model.performVisibilityAction(.stop) }
    let decision = try #require(model.lastReveal)
    #expect(decision.reason == .userReveal)
    fixture.recorder.release()
    await fixture.settle()
    #expect(model.lastReveal == decision && model.message == nil)
    #expect(model.resumesOnOpen == external)
    #expect(fixture.recorder.requests.count == 1 && model.pendingMenuBarOrder == nil)
    #expect(try fixture.store.load() == model.layout)
  }

  @Test("An external reveal discards queued order work before cancelling the in-flight move")
  func externalRevealDiscardsQueuedOrder() async throws {
    let fixture = try Fixture()
    defer { fixture.recorder.release(); fixture.close() }
    let model = fixture.model
    let original = model.layout
    fixture.recorder.holdNextRequest = true
    model.undoManager.beginUndoGrouping()
    model.setOrder([Fixture.tunnelblick, Fixture.broglow], undoable: true)
    model.undoManager.endUndoGrouping()
    await fixture.waitForRequestCount(1)
    model.undoManager.undo()
    #expect(model.layout == original)
    #expect(model.pendingMenuBarOrder?.compactMap(\.identity.persistentKey)
      == [Fixture.broglow, Fixture.tunnelblick])
    fixture.notifyExternalReveal()
    #expect(model.pendingMenuBarOrder == nil)
    fixture.recorder.release()
    await fixture.settle()
    #expect(fixture.recorder.requests == [[Fixture.tunnelblick, Fixture.broglow]])
    #expect(model.pendingMenuBarOrder == nil)
    #expect(try fixture.store.load() == original)
    #expect(!model.busy)
  }
}

@MainActor
private final class OrderRecorder {
  weak var model: AppModel?
  var requests: [[String]] = []
  var reveals = 0
  var failure: Error?
  var holdNextRequest = false
  private var continuation: CheckedContinuation<Void, Never>?

  func apply(_ items: [ClassifiedSourceItem]) async throws {
    requests.append(items.compactMap(\.identity.persistentKey))
    // Stand in for an active inventory scan so operation completion never scans the real desktop.
    model?.scanning = true
    if holdNextRequest {
      holdNextRequest = false
      await withCheckedContinuation { continuation = $0 }
    }
    if let failure { throw failure }
  }

  func release() {
    let continuation = continuation
    self.continuation = nil
    continuation?.resume()
  }
}

@MainActor
private final class Fixture {
  static let broglow = "example.broglow"
  static let tunnelblick = "example.tunnelblick"
  static let missing = "example.missing"
  static let protected = "com.apple.controlcenter"
  static let dropdownFirst = "example.dropdown.first"
  static let dropdownSecond = "example.dropdown.second"

  let model: AppModel
  let recorder = OrderRecorder()
  let store: LayoutStore
  private let controls: StatusBarFixture
  private let directory: URL

  init(restoreLayout: Bool = false) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    store = LayoutStore(url: directory.appendingPathComponent("layout.json"))
    var layout = SavedLayout(items: [
      SavedItem(id: Self.broglow), SavedItem(id: Self.tunnelblick), SavedItem(id: Self.missing),
      SavedItem(id: Self.protected), SavedItem(id: Self.dropdownFirst, placement: .dropdown),
      SavedItem(id: Self.dropdownSecond, placement: .dropdown),
    ])
    if restoreLayout {
      layout.items.removeLast()
      layout.items.insert(SavedItem(id: Self.dropdownSecond, placement: .alwaysHidden), at: 0)
    }
    try store.save(layout)
    controls = StatusBarFixture()
    let recorder = recorder
    model = AppModel(native: controls.native, store: store, applyMenuBarOrder: { try await recorder.apply($0) })
    recorder.model = model
    let onReveal = controls.native.onReveal
    controls.native.onReveal = { recorder.reveals += 1; onReveal?() }
    model.permissionGranted = true
    model.scanComplete = true
    model.undoManager.groupsByEvent = false
    model.items = IdentityAssessor().classify(layout.items.enumerated().compactMap { index, saved in
      guard saved.id != Self.missing else { return nil }
      return RawSourceItemObservation(runtimeID: "fixture:\(index)", processIdentifier: Int32(100 + index),
        bundleIdentifier: saved.id, applicationName: saved.id, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1200 + Double(index * 24), y: 0, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(identifierCandidate: "fixture"),
        observedOrder: index)
    })
  }

  func settle() async {
    for _ in 0..<1_000 {
      if !model.busy { return }
      await Task.yield()
    }
    Issue.record("The synthetic native-order operation did not finish")
  }

  func waitForRequestCount(_ count: Int) async {
    for _ in 0..<1_000 {
      if recorder.requests.count >= count { return }
      await Task.yield()
    }
    Issue.record("The synthetic native-order request was not delivered")
  }

  func notifyExternalReveal() {
    controls.native.onExternalReveal?()
  }

  func close() {
    controls.close(stopping: model)
    try? FileManager.default.removeItem(at: directory)
  }
}
