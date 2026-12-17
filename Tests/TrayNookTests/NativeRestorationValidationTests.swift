import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Selected restoration validation")
@MainActor
struct NativeRestorationValidationTests {
  private let frame = ItemFrame(x: 1200, y: 6, width: 24, height: 24)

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
    }, rebindSelected: {
      stages.append("selectedAX")
      return frame
    })
    #expect(result.frame == frame)
    #expect(stages == ["native", "selectedAX", "native"])
  }

  @Test("A selected AX failure never authorizes restoration")
  func selectedFailureBlocks() async {
    await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try await NativeMenuBarController.readSelectedRestoration(readState: { 1 }, rebindSelected: {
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
        }, rebindSelected: { frame })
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
          rebindSelected: {
            if attempts == 1 { windows = [moved] }
            return frame
          }, onStateChanged: { stateChanges += 1 })
        return try #require(verified.state.first).frame
      }, move: {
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
