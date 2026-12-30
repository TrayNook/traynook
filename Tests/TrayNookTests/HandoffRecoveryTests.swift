import Foundation
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Selected item return recovery")
@MainActor
struct HandoffRecoveryTests {
  @Test("Only a verified return of the interrupted promotion clears its dropdown notice")
  func interruptedPromotionFeedback() async throws {
    let first = UUID(), second = UUID()
    var feedback = DropdownFeedback()
    let retry = L("Couldn’t open the menu. Try again.")
    let interruption = NativeMenuActionError.inputInterrupted
    feedback.record(interruption, activation: .init(.preparation), pendingReturn: first)
    #expect(feedback.message == retry)
    feedback.restored(nil)
    #expect(feedback.message == retry)
    feedback.record(interruption, activation: .init(.preparation), pendingReturn: second)
    feedback.restored(first)
    #expect(feedback.message == retry)
    var attempts = 0
    try await NativeMenuBarController.retrySelectedReturn(isPending: { attempts < 2 }, restore: {
      attempts += 1
      #expect(feedback.message == retry)
      if attempts == 1 { throw interruption }
      feedback.restored(second)
    }, sleep: { _ in })
    #expect(attempts == 2)
    #expect(feedback.message == nil)

    feedback.record(interruption, activation: .init(.previousReturn), pendingReturn: first)
    feedback.restored(first)
    #expect(feedback.message == retry)
    feedback.record(NativeMenuActionError.inventoryUnavailable, activation: .init(.preparation), pendingReturn: first)
    feedback.restored(first)
    #expect(feedback.message == L("Couldn’t verify this icon. Click it to try again."))
  }

  @Test("Only an interruption before delivery suggests opening the menu again", arguments: [false, true])
  func interruptedDeliveryFeedback(_ pressed: Bool) async throws {
    let progress = AppModel.ActivationProgress(.delivery)
    var feedback = DropdownFeedback()
    var attempts = 0
    do {
      try await AppModel.deliverActivationOnce(progress: progress, activate: { started in
        attempts += 1
        if pressed { started() }
        throw NativeMenuActionError.inputInterrupted
      }, cleanupUndelivered: { Issue.record("Unexpected cleanup") })
    } catch {
      feedback.record(error, activation: progress, pendingReturn: nil)
    }
    #expect(attempts == 1)
    #expect(feedback.message == (pressed
      ? L("Check the app before trying again.") : L("Couldn’t open the menu. Try again.")))
    let id = UUID()
    feedback.record(NativeMenuActionError.inputInterrupted, activation: .init(.selectedReturn), pendingReturn: id)
    #expect(feedback.message == L("Close the dropdown to return the icon."))
    feedback.restored(id)
    #expect(feedback.message == nil)
  }

  private let source = NativeMenuBarController.StatusWindowBinding(id: 10, pid: 100, bundle: "example.source")
  private let original = NativeMenuBarController.StatusWindowBinding(id: 20, pid: 200, bundle: "example.neighbor")
  private let boundary = NativeMenuBarController.StatusWindowBinding(id: 30, pid: 300, bundle: "example.traynook")

  @Test("An owner lookup can settle after promotion without accepting a changed window")
  func landingBindings() throws {
    typealias Binding = NativeMenuBarController.StatusWindowBinding
    let expected = [source, original, boundary]
    let unknown = Binding(id: original.id, pid: original.pid, bundle: nil)
    func ready(_ current: [Binding]) throws -> Bool {
      try NativeMenuBarController.landingBindingsReady(expected, current: current)
    }
    #expect(try !ready([source, unknown, boundary]))
    #expect(try ready(expected))
    for changed in [[source, boundary], [source, source, boundary],
      [source, Binding(id: 21, pid: original.pid, bundle: nil), boundary],
      [source, Binding(id: original.id, pid: 999, bundle: nil), boundary],
      [source, Binding(id: original.id, pid: original.pid, bundle: "example.replaced"), boundary]] {
      #expect(throws: NativeMenuActionError.inventoryUnavailable) { try ready(changed) }
    }
  }

  @Test("An incomplete scan can recover in the same click before the first drag",
    arguments: [0, 1, 2, 3])
  func retryBeforePromotion(_ failures: Int) async throws {
    var reads = 0, waits = 0, moves = 0, clicks = 0
    do {
      try await NativeMenuBarController.retryBeforePromotion(until: .now + .seconds(3),
        canRetry: { moves == 0 }, pause: { waits += 1 }) {
        reads += 1
        if reads <= failures { throw NativeMenuActionError.inventoryUnavailable }
        moves += 1
      }
      try await AppModel.deliverActivationOnce(activate: { started in
        started()
        clicks += 1
      }, cleanupUndelivered: { Issue.record("Unexpected cleanup") })
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(failures == 3)
    }
    #expect(reads == min(failures + 1, 3))
    #expect(waits == min(failures, 2))
    #expect(moves == (failures < 3 ? 1 : 0))
    #expect(clicks == moves)
  }

  @Test("A posted drag, invalidated request, interruption or expired deadline cannot start another preparation",
    arguments: ["posted", "duringWait", "cancelled", "expired", "interrupted", "denied"])
  func stopPreparation(_ reason: String) async {
    var reads = 0, waits = 0
    var current = true
    let task = Task { @MainActor in
      let deadline = ContinuousClock.now.advanced(by: reason == "expired" ? .zero : .seconds(3))
      try await NativeMenuBarController.retryBeforePromotion(until: deadline, canRetry: { current }, pause: {
        waits += 1
        if reason == "duringWait" { current = false }
        if reason == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
      }) {
        reads += 1
        if reason == "posted" { current = false }
        if reason == "interrupted" { throw NativeMenuActionError.inputInterrupted }
        if reason == "denied" { throw AppError.message("Denied") }
        throw NativeMenuActionError.inventoryUnavailable
      }
    }
    do {
      try await task.value
      Issue.record("Prepared a refused activation")
    } catch is CancellationError {
      #expect(reason == "cancelled")
    } catch {
      #expect(reason != "cancelled")
    }
    #expect(reads == (reason == "expired" ? 0 : 1))
    #expect(waits == (["duringWait", "cancelled"].contains(reason) ? 1 : 0))
  }

  @Test("A vanished return neighbor falls back to the validated separator")
  func missingNeighborUsesBoundary() throws {
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: [source, boundary]) == boundary)
    let reused = NativeMenuBarController.StatusWindowBinding(id: original.id, pid: original.pid,
      bundle: "example.replacement")
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
        boundary: boundary, current: [source, reused, boundary])
    }
  }

  @Test("Existing anchors retain their position, while vanished sources never move replacements")
  func exactBindingsRemainRequired() throws {
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: [source, original, boundary]) == original)
    let replacement = NativeMenuBarController.StatusWindowBinding(id: source.id, pid: source.pid,
      bundle: "example.replacement")
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
        boundary: boundary, current: [replacement, original, boundary])
    }
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: [original, boundary]) == nil)
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
        boundary: boundary, current: [source])
    }
  }

  @Test("Transient return failures retry only restoration after a paced delay")
  func transientReturnRetries() async throws {
    var pending = true
    var attempts = 0
    var delays: [Duration] = []
    try await NativeMenuBarController.retrySelectedReturn(isPending: { pending }, restore: {
      attempts += 1
      if attempts == 1 { throw NativeMenuActionError.inventoryUnavailable }
      pending = false
    }, sleep: { delays.append($0) })
    #expect(attempts == 2)
    #expect(delays == [.seconds(3)])
    #expect(!pending)
  }

  @Test("Cancellation and permanent failures do not replay the return")
  func permanentFailuresStop() async {
    for error: Error in [CancellationError(), NativeMenuActionError.responseTimedOut,
      AppError.message("ambiguous source")] {
      var attempts = 0
      var delays = 0
      await #expect(throws: (any Error).self) {
        try await NativeMenuBarController.retrySelectedReturn(isPending: { true }, restore: {
          attempts += 1
          throw error
        }, sleep: { _ in delays += 1 })
      }
      #expect(attempts == 1)
      #expect(delays == 0)
    }
  }

  @Test("Selected return diagnostics keep the stage of a terminal refusal")
  func terminalReturnRefusalKeepsStage() {
    for stage: DiagnosticHistory.SelectedReturnRefusal in [.targetedMove, .returnPosition] {
      #expect(NativeMenuBarController.selectedReturnRefusal(at: stage,
        outcome: .failed, reason: .unknown) == stage)
    }
    #expect(NativeMenuBarController.selectedReturnRefusal(at: .controlGeometry,
      outcome: .deferred, reason: .inventoryUnavailable) == .controlGeometry)
    #expect(NativeMenuBarController.selectedReturnRefusal(at: .targetedMove,
      outcome: .deferred, reason: .inputInterrupted) == nil)
    #expect(NativeMenuBarController.selectedReturnRefusal(at: .targetedMove,
      outcome: .cancelled, reason: nil) == nil)
  }

  @Test("A completed return performs no further native work")
  func completedReturnDoesNotReplay() async throws {
    var attempts = 0
    var delays = 0
    try await NativeMenuBarController.retrySelectedReturn(isPending: { false }, restore: {
      attempts += 1
    }, sleep: { _ in delays += 1 })
    #expect(attempts == 0)
    #expect(delays == 0)
  }

  @Test("An unstable return slot can settle within the original deadline without a second move")
  func returnPositionSettles() async throws {
    let neighbor = ItemFrame(x: -700, y: 0, width: 30, height: 24)
    let boundary = ItemFrame(x: -660, y: 0, width: 1700, height: 24)
    var positions = [1200.0, -730, -740, -730, -730]
    var moves = 0
    var elapsed = Duration.zero
    let start = ContinuousClock.now
    try await NativeMenuBarController.verifySelectedReturn(restored: {
      let x = try #require(positions.first)
      positions.removeFirst()
      return NativeMenuBarController.restorationVerified(
        source: ItemFrame(x: x, y: 0, width: 30, height: 24),
        destination: neighbor, boundary: boundary, originalGap: 0)
    }, move: { moves += 1 }, pause: {
      elapsed += .milliseconds(20)
    }, now: { start.advanced(by: elapsed) })
    #expect(positions.isEmpty)
    #expect(moves == 1)
    #expect(elapsed == .milliseconds(20))
  }

  @Test("A persistent mismatch stops at the deadline and cannot replay a move automatically")
  func returnPositionTimeout() async {
    var moves = 0
    var elapsed = Duration.zero
    let start = ContinuousClock.now
    do {
      try await NativeMenuBarController.verifySelectedReturn(restored: { false },
        move: { moves += 1 }, pause: { elapsed += .milliseconds(20) },
        now: { start.advanced(by: elapsed) })
      Issue.record("Accepted an unverified return")
    } catch {
      #expect(!NativeMenuBarController.shouldRetrySelectedReturn(after: error))
      #expect(NativeMenuBarController.diagnosticReason(error) == .returnPositionUnverified)
    }
    #expect(elapsed == .milliseconds(500))
    #expect(moves == 1)
  }

  @Test("An initially matching slot that shifts is rechecked without moving the item")
  func returnPositionAlreadyMatched() async throws {
    var reads = 0
    var waits = 0
    try await NativeMenuBarController.verifySelectedReturn(restored: {
      reads += 1
      return reads != 2
    }, move: { Issue.record("Moved an already returned item") }, pause: { waits += 1 })
    #expect(reads == 4)
    #expect(waits == 1)
  }

  @Test("A new dropdown choice can finish a missed return only after a fresh hidden check",
    arguments: [true, false])
  func nextChoiceAfterMissedReturn(hidden: Bool) async throws {
    let start = ContinuousClock.now
    var elapsed = Duration.zero
    var moves = 0, checks = 0, deliveries = 0
    do {
      try await NativeMenuBarController.verifySelectedReturn(restored: { false },
        move: { moves += 1 }, pause: { elapsed += .milliseconds(20) },
        now: { start.advanced(by: elapsed) }, confirmHidden: {
          checks += 1
          #expect(elapsed == .milliseconds(500))
          return hidden
        })
      try await AppModel.deliverActivationOnce(activate: { started in
        started()
        deliveries += 1
      }, cleanupUndelivered: { Issue.record("The new action was delivered") })
    } catch {
      #expect(!hidden)
      #expect(NativeMenuBarController.diagnosticReason(error) == .returnPositionUnverified)
    }
    #expect(moves == 1 && checks == 1)
    #expect(deliveries == (hidden ? 1 : 0))
  }

  @Test("Only the original, unambiguously hidden window can release the next dropdown choice",
    arguments: ["shifted", "otherOwner", "visible", "visibleCopy", "overlap", "missing", "newID",
      "wrongPID", "wrongBundle", "otherRow", "onDisplay", "clipped", "crossing", "staleAX", "unknown"])
  func verifiedHiddenReturn(_ scenario: String) {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let divider = ItemFrame(x: -549, y: 7.5, width: 1730, height: 22)
    let original = RawSourceItemObservation(runtimeID: "source", processIdentifier: source.pid,
      bundleIdentifier: scenario == "wrongBundle" ? "example.other" : source.bundle,
      applicationName: nil, role: "AXMenuBarItem",
      frame: ItemFrame(x: scenario == "clipped" ? 335 : -733, y: 7.5, width: 18, height: 22),
      actions: ["AXPress"], metadata: .init(), observedOrder: 0,
      isOnscreen: scenario == "unknown" ? nil : false, statusWindowIdentifier: source.id)
    let x = scenario == "onDisplay" ? 1200.0 : (scenario == "crossing" ? -565.0 : -703.0)
    let frame = ItemFrame(x: x, y: scenario == "otherRow" ? -1117 : 0, width: 34, height: 37)
    let selected = ItemFrame(x: scenario == "staleAX" ? -733 : x + 8, y: frame.y + 7.5, width: 18, height: 22)
    var windows = [StatusWindowState(processIdentifier: scenario == "wrongPID" ? 101 : source.pid,
      windowIdentifier: scenario == "newID" ? 11 : source.id, frame: frame, isOnscreen: scenario == "visible")]
    if scenario == "missing" { windows = [] }
    if ["visibleCopy", "overlap", "otherOwner"].contains(scenario) {
      windows.append(StatusWindowState(processIdentifier: scenario == "otherOwner" ? 200 : source.pid,
        windowIdentifier: 20, frame: scenario == "overlap" ? frame : ItemFrame(x: 1200, y: 0, width: 34, height: 37),
        isOnscreen: scenario != "overlap"))
    }
    #expect(NativeMenuBarController.verifiedHiddenReturn(original, binding: source, selected: selected,
      windows: windows, boundary: divider, display: display) == ["shifted", "otherOwner"].contains(scenario))
  }

  @Test("A lost binding or cancellation stops return verification immediately")
  func returnPositionInvalidated() async {
    var reads = 0
    await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try await NativeMenuBarController.verifySelectedReturn(restored: {
        reads += 1
        if reads == 3 { throw NativeMenuActionError.inventoryUnavailable }
        return reads == 2
      }, move: {}, pause: { Issue.record("Waited after losing the binding") })
    }
    #expect(reads == 3)
    await #expect(throws: CancellationError.self) {
      try await NativeMenuBarController.verifySelectedReturn(restored: { false },
        move: {}, pause: { throw CancellationError() })
    }
  }

  @Test("A promoted source returns after proven pre-delivery failure without replaying activation",
    arguments: [NativeMenuActionError.inputNotIdle, .inventoryUnavailable])
  func undeliveredActivationReturns(_ failure: NativeMenuActionError) async throws {
    var promoted = true
    var pending = true
    var activationAttempts = 0
    var cleanupScheduled = false
    var returnAttempts = 0
    var delays: [Duration] = []
    await #expect(throws: failure) {
      try await AppModel.deliverActivationOnce(activate: { _ in
        #expect(promoted)
        activationAttempts += 1
        throw failure
      }, cleanupUndelivered: { cleanupScheduled = true })
    }
    #expect(cleanupScheduled)
    if cleanupScheduled {
      try await NativeMenuBarController.retrySelectedReturn(isPending: { pending }, restore: {
        returnAttempts += 1
        if returnAttempts == 1 { throw NativeMenuActionError.inputNotIdle }
        promoted = false
        pending = false
      }, sleep: { delays.append($0) })
    }
    #expect(activationAttempts == 1)
    #expect(returnAttempts == 2)
    #expect(delays == [.seconds(3)])
    #expect(!promoted)
  }

  @Test("Inventory invalidation after delivery starts cannot be treated as undelivered")
  func lateInventoryFailureIsNotUndelivered() async {
    var activationAttempts = 0
    var cleanupAttempts = 0
    await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try await AppModel.deliverActivationOnce(activate: { deliveryStarted in
        activationAttempts += 1
        deliveryStarted()
        throw NativeMenuActionError.inventoryUnavailable
      }, cleanupUndelivered: { cleanupAttempts += 1 })
    }
    #expect(activationAttempts == 1)
    #expect(cleanupAttempts == 0)
  }

  @Test("Uncertain delivery and cancellation never trigger undelivered-action cleanup")
  func uncertainDeliveryIsNotCleanedUp() async {
    for error: Error in [NativeMenuActionError.responseTimedOut, NativeMenuActionError.inputInterrupted,
      NativeMenuActionError.placementInterrupted, CancellationError(), AppError.message("unknown delivery")] {
      var cleanupAttempts = 0
      await #expect(throws: (any Error).self) {
        try await AppModel.deliverActivationOnce(activate: { _ in throw error },
          cleanupUndelivered: { cleanupAttempts += 1 })
      }
      #expect(cleanupAttempts == 0)
    }
  }

  @Test("Explicit cancellation prevents delivery and new cleanup work")
  func cancelledActivationDoesNotScheduleCleanup() async {
    var activationAttempts = 0
    var cleanupAttempts = 0
    let operation = Task { @MainActor in
      await #expect(throws: CancellationError.self) {
        try await AppModel.deliverActivationOnce(activate: { _ in activationAttempts += 1 },
          cleanupUndelivered: { cleanupAttempts += 1 })
      }
    }
    operation.cancel()
    _ = await operation.value
    #expect(activationAttempts == 0)
    #expect(cleanupAttempts == 0)
  }

  @Test("An original neighbor moved visibly cannot be used as a hidden return destination")
  func visibleNeighborUsesBoundary() throws {
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: [source, original, boundary], preferredIsHidden: false) == boundary)
    #expect(!NativeMenuBarController.restorationVerified(
      source: ItemFrame(x: 1200, y: 0, width: 24, height: 37),
      destination: ItemFrame(x: 1224, y: 0, width: 24, height: 37),
      boundary: ItemFrame(x: -599, y: 7.5, width: 1730, height: 22), originalGap: 0))
    #expect(NativeMenuBarController.restorationVerified(
      source: ItemFrame(x: -645, y: 0, width: 38, height: 37),
      destination: ItemFrame(x: -607, y: 0, width: 1746, height: 37),
      boundary: ItemFrame(x: -599, y: 7.5, width: 1730, height: 22), originalGap: nil))
  }

  @Test("A missing or moved right neighbor falls back to the validated left neighbor",
    arguments: [false, true])
  func alternateNeighborPreservesSlot(rightStillPresent: Bool) throws {
    let alternate = NativeMenuBarController.StatusWindowBinding(id: 40, pid: 400, bundle: "example.alternate")
    let current = [source, alternate, boundary] + (rightStillPresent ? [original] : [])
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: current, preferredIsHidden: false,
      alternate: alternate, alternateIsInSection: { $0 == alternate }) == alternate)
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: current, preferredIsHidden: false,
      alternate: alternate, alternateIsInSection: { _ in false }) == boundary)
    let reused = NativeMenuBarController.StatusWindowBinding(id: alternate.id, pid: alternate.pid,
      bundle: "example.replacement")
    #expect(try NativeMenuBarController.restorationAnchor(source: source, preferred: original,
      boundary: boundary, current: [source, reused, boundary],
      alternate: alternate, alternateIsInSection: { _ in true }) == boundary)
  }

  @Test("A left-neighbor return must land to its right at the original gap and stay hidden")
  func verifiesTheLeftNeighborSlot() {
    let neighbor = ItemFrame(x: -800, y: 0, width: 30, height: 24)
    let boundary = ItemFrame(x: -709, y: 0, width: 1700, height: 24)
    func verified(x: Double) -> Bool {
      NativeMenuBarController.restorationVerified(source: ItemFrame(x: x, y: 0, width: 30, height: 24),
        destination: neighbor, boundary: boundary, originalGap: 0, afterDestination: true)
    }
    #expect(verified(x: -770))
    #expect(!verified(x: -740))
    #expect(!verified(x: -830))
    #expect(!verified(x: 991))
  }

  @Test("Confirmed owner termination retires an open-menu handoff without moving its replacement")
  func terminatedOwnerReleasesPendingHandoff() throws {
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [])
    state.menuOpened()
    let dismissed = state.dismissed(currentWindows: [], ownerTerminated: true, at: .now)
    #expect(dismissed)
    var pending = true
    if dismissed {
      let destination = try NativeMenuBarController.restorationAnchor(source: source,
        preferred: original, boundary: boundary, current: [original, boundary])
      if destination == nil { pending = false }
    }
    #expect(!pending)

    var unobservable = NativeMenuInteraction.DismissalState(windowsBefore: nil)
    let terminatedWithoutUI = unobservable.dismissed(currentWindows: nil,
      ownerTerminated: true, at: .now)
    #expect(terminatedWithoutUI)
  }
}
