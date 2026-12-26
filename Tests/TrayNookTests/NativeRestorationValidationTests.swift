import Foundation
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Selected restoration validation")
@MainActor
struct NativeRestorationValidationTests {
  private let frame = ItemFrame(x: 1200, y: 6, width: 24, height: 24)

  @Test("Only a previously promoted singleton can return via another display's verified AX window",
    arguments: ["switched", "disconnected", "missing", "extra", "recreated", "wrongPID", "sibling",
      "differentAX", "otherRow", "unmeasured", "duplicateRow", "resized", "incomplete", "sameWindow"])
  func promotedCopies(_ scenario: String) throws {
    let first = ItemFrame(x: 0, y: 0, width: 1500, height: 24)
    let second = ItemFrame(x: 1500, y: -320, width: 1800, height: 32)
    func window(_ id: UInt32, _ row: ItemFrame, visible: Bool = true, width: Double = 26,
      measured: Bool = true, pid: Int32 = 42) -> StatusWindowState {
      StatusWindowState(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: visible ? row.x + 1210 : -2200, y: row.y, width: width, height: row.height),
        isOnscreen: visible, menuBarRow: visible && measured ? row : nil)
    }
    func source(_ w: StatusWindowState, identifier: String = "tray") -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "42:0", processIdentifier: 42,
        bundleIdentifier: "example.tray", applicationName: "Fixture", role: "AXMenuBarItem", frame: w.frame,
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(identifierCandidate: identifier),
        observedOrder: 0, isOnscreen: w.isOnscreen, statusWindowIdentifier: w.windowIdentifier)])[0]
    }
    func snapshot(_ items: [ClassifiedSourceItem], _ windows: [StatusWindowState],
      complete: Bool = true) -> InventorySnapshot {
      InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: complete ? .complete : .incomplete,
        items: items, statusWindows: windows, warnings: [], metrics: ScanMetrics(durationMilliseconds: 1,
          inspectedApplicationCount: 1, sourceItemCount: items.count))
    }
    let hidden = [window(10, first, visible: false), window(11, second, visible: false)]
    let original = source(hidden[0])
    let before = snapshot([original], hidden)
    let promoted = [window(10, first), window(11, second)]
    let copies = try #require(NativeMenuBarController.PromotedCopies(source: original, display: 1,
      before: before, after: promoted))
    #expect(NativeMenuBarController.PromotedCopies(source: original, display: 1,
      before: before, after: [promoted[0], window(12, second)]) == nil)
    #expect(NativeMenuBarController.PromotedCopies(source: original, display: 1,
      before: before, after: [promoted[0], window(11, first)]) == nil)
    let current = window(scenario == "recreated" ? 13 : 11, scenario == "duplicateRow" ? first : second,
      width: scenario == "resized" ? 30 : 26, measured: scenario != "unmeasured", pid: scenario == "wrongPID" ? 48 : 42)
    var windows = [current]
    if !["missing", "disconnected"].contains(scenario) { windows.append(promoted[0]) }
    if scenario == "extra" { windows.append(window(12, second)) }
    var items = [source(scenario == "sameWindow" ? promoted[0] : current,
      identifier: scenario == "differentAX" ? "other" : "tray")]
    if scenario == "sibling" { items.append(original) }
    let result = copies.returnBinding(original: original,
      snapshot: snapshot(items, windows, complete: scenario != "incomplete"),
      displayFrame: scenario == "otherRow" ? first : second, originalDisplayConnected: scenario != "disconnected")
    let expected = NativeMenuBarController.StatusWindowBinding(id: 11, pid: 42, bundle: "example.tray")
    #expect(result == (["switched", "disconnected"].contains(scenario) ? expected : nil))
  }

  @Test("Nested scans share the remaining verification budget")
  func nestedDeadline() {
    let now = ContinuousClock.now
    #expect(NativeMenuBarController.scanBudget(until: now, now: now) == nil)
    #expect(NativeMenuBarController.scanBudget(until: now.advanced(by: .milliseconds(5)), now: now) == nil)
    #expect(NativeMenuBarController.scanBudget(until: now.advanced(by: .milliseconds(125)), now: now) == 0.125)
    #expect(NativeMenuBarController.scanBudget(until: now.advanced(by: .seconds(5)), now: now) == 2)
  }

  @Test("Restoration rebinds only the selected source between fresh native states")
  func selectedOnlyRead() async throws {
    let source = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: frame, isOnscreen: true)
    let unrelated = StatusWindowState(processIdentifier: 200, windowIdentifier: 20,
      frame: ItemFrame(x: 1250, y: 6, width: 24, height: 24), isOnscreen: true)
    var stages: [String] = []
    // The unrelated owner can have unavailable AX; its native window remains verifiable.
    let result = try await NativeMenuBarController.readSelectedRestoration(readState: {
      stages.append("native")
      return [source, unrelated]
    }, rebindSelected: { snapshot in
      stages.append("selectedAX")
      return try #require(snapshot.first).frame
    })
    #expect(result.frame == frame)
    #expect(stages == ["native", "selectedAX", "native"])
  }

  @Test("A selected AX failure never authorizes restoration")
  func selectedFailureBlocks() async {
    await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try await NativeMenuBarController.readSelectedRestoration(readState: { 1 }, rebindSelected: { _ in
        throw NativeMenuActionError.inventoryUnavailable
      })
    }
  }

  @Test("Changed native bindings, geometry, or visibility invalidate selected AX results")
  func changedNativeStateBlocks() async {
    let before = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: frame, isOnscreen: true)
    let changes = [
      StatusWindowState(processIdentifier: 200, windowIdentifier: 10, frame: frame, isOnscreen: true),
      StatusWindowState(processIdentifier: 100, windowIdentifier: 11, frame: frame, isOnscreen: true),
      StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
        frame: ItemFrame(x: 1250, y: 6, width: 24, height: 24), isOnscreen: true),
      StatusWindowState(processIdentifier: 100, windowIdentifier: 10, frame: frame, isOnscreen: false),
    ]
    for changed in changes {
      var reads = 0
      await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        try await NativeMenuBarController.readSelectedRestoration(readState: {
          reads += 1
          return reads == 1 ? before : changed
        }, rebindSelected: { _ in frame })
      }
    }
  }

  @Test("A return waits through a native race, then moves once without repeating activation")
  func racedReturnRetriesBeforePostingInput() async throws {
    let source = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: frame, isOnscreen: true)
    let moved = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: 1250, y: 6, width: 24, height: 24), isOnscreen: true)
    var windows = [source]
    var activationCount = 0
    var attempts = 0
    var idleChecks = 0
    var stateChanges = 0
    var returnPosts = 0
    var pending = true

    try await AppModel.deliverActivationOnce(activate: { _ in activationCount += 1 },
      cleanupUndelivered: { Issue.record("Successful activation should not schedule cleanup.") })
    try await NativeMenuBarController.retrySelectedReturn(isPending: { pending }, restore: {
      attempts += 1
      try await NativeMenuBarController.moveSelectedReturn(from: frame, waitForIdle: {
        idleChecks += 1
      }, revalidate: {
        let verified = try await NativeMenuBarController.readSelectedRestoration(readState: { windows },
          rebindSelected: { _ in
            if attempts == 1 { windows = [moved] }
            return frame
          }, onStateChanged: { stateChanges += 1 })
        return try #require(verified.state.first).frame
      }, interruptedByDisplay: { false }, move: {
        returnPosts += 1
        pending = false
      })
    }, sleep: { delay in
      try #require(attempts == 1, "The second attempt should succeed after the native state settles.")
      #expect(delay == .seconds(3))
      #expect(returnPosts == 0 && activationCount == 1 && pending)
      windows = [source]
    })

    #expect(attempts == 2 && idleChecks == 2 && stateChanges == 1)
    #expect(returnPosts == 1 && activationCount == 1 && !pending)
  }

  @Test("A display change cancels only the relay and a settled emergency release needs no second drag",
    arguments: [false, true])
  func interruptedReturnRelay(releaseLanded: Bool) async throws {
    var pending = true
    var restored = false
    var attempts = 0, drags = 0, delays = 0, confirmations = 0
    try await NativeMenuBarController.retrySelectedReturn(isPending: { pending }, restore: {
      attempts += 1
      try await NativeMenuBarController.verifySelectedReturn(restored: {
        if restored { confirmations += 1 }
        return restored
      }, move: {
        try await NativeMenuBarController.moveSelectedReturn(from: frame,
          waitForIdle: {}, revalidate: { frame }, interruptedByDisplay: { attempts == 1 }, move: {
            drags += 1
            if attempts == 1 {
              _ = try await TargetedMenuBarEventRelay.waitForDelivery(
                delivered: { false }, cancelled: { true }, postingRejected: { false })
            }
            restored = true
          })
      }, pause: { Issue.record("The second attempt should settle immediately.") })
      pending = false
    }, sleep: { delay in
      try #require(attempts == 1 && pending)
      #expect(delay == .seconds(3))
      delays += 1
      restored = releaseLanded
    })
    #expect(attempts == 2 && delays == 1 && !pending)
    #expect(drags == (releaseLanded ? 1 : 2))
    #expect(confirmations == 2)
  }

  @Test("Cancelling the task or clearing the pending return prevents a relay retry",
    arguments: [false, true])
  func cancelledReturnRelay(cancelTask: Bool) async {
    let task = Task { @MainActor in
      try await NativeMenuBarController.moveSelectedReturn(from: frame,
        waitForIdle: {}, revalidate: { frame }, interruptedByDisplay: { cancelTask }, move: {
          if cancelTask { withUnsafeCurrentTask { $0?.cancel() } }
          throw CancellationError()
        })
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test("Selected AX frames must overlap the exact current native source window")
  func selectedFrameMustMatchBoundWindow() {
    #expect(NativeMenuBarController.selectedReturnFrameMatches(frame, window: frame))
    #expect(!NativeMenuBarController.selectedReturnFrameMatches(
      ItemFrame(x: 1250, y: 6, width: 24, height: 24), window: frame))
    #expect(!NativeMenuBarController.selectedReturnFrameMatches(
      ItemFrame(x: 1200, y: 50, width: 24, height: 24), window: frame))
    #expect(!NativeMenuBarController.selectedReturnFrameMatches(
      ItemFrame(x: .nan, y: 6, width: 24, height: 24), window: frame))
  }
}
