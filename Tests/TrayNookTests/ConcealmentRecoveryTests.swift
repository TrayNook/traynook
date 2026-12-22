import AppKit
import Combine
@testable import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Concealment recovery", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct ConcealmentRecoveryTests {
  @Test("The gear opens immediately during native work without enabling a second action")
  func openWhileBusy() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.busy = true
    model.dropdownOpened()
    #expect(model.dropdownShown && model.busy && !model.canApplyLayout)
    #expect(model.dropdownGuidance != nil)
    model.dropdownClosed()
    #expect(!model.dropdownShown && model.busy)
  }

  @Test("A populated dropdown explains a failed inventory and clears guidance after recovery")
  func disabledDropdownGuidance() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    try #require(!model.dropdownItems.isEmpty)
    model.scanComplete = false
    #expect(model.dropdownGuidance != nil)
    model.scanComplete = true
    #expect(model.dropdownGuidance == nil)
  }

  @Test("Reopening after Show All resumes a verified layout even when a visible owner times out",
    arguments: ["mirror", "budget", "mirrorHidden"])
  func resumeOnOpenDuringTimeout(_ change: String) async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.reveal()
    let snapshot = TimeoutInventory.snapshot(change)
    if model.acceptScanStatus(snapshot) { model.items = snapshot.items }
    #expect(model.canApplyLayout == (change == "mirror"))
    #expect(!model.canEdit)
    model.dropdownOpened()
    #expect(model.dropdownShown)
    #expect(model.busy == (change == "mirror"))
    model.reveal()
    try await waitUntil { !model.busy }
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("A transient refusal during automatic resume waits for the dropdown to close and input to settle")
  func interruptedDropdownResume() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    scanner.set(fixture.snapshot())
    model.reveal()
    // Fail at native readiness before any input is posted.
    model.native.remove()
    model.dropdownOpened()
    try #require(model.busy)
    try await waitUntil { !model.busy }
    #expect(model.dropdownShown && !model.concealed)
    let retry = try #require(model.reapplyNotBefore)
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    model.dropdownClosed()
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: false))
    #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: true))
  }

  @Test("An empty dropdown never starts native layout work")
  func noHiddenItems() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.reveal()
    model.layout.items = []
    model.dropdownOpened()
    #expect(model.dropdownShown && !model.busy)
  }

  @Test("Resume Layout survives a transient native refusal and still honors Keep All Visible")
  func interruptedExplicitResume() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    scanner.set(fixture.snapshot())
    model.reveal()
    model.native.remove()
    model.performVisibilityAction(.resume)
    try #require(model.busy)
    try await waitUntil { !model.busy }
    #expect(model.reapplyNotBefore != nil)
    #expect(model.visibilityAction == .keepVisible)
    model.performVisibilityAction(.keepVisible)
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
  }

  @Test("Opening the tray during a failed poll resumes Show All after the next clean scan")
  func resumeOnOpenAfterUnavailablePoll() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.reveal()
    #expect(!model.acceptScanStatus(TimeoutInventory.snapshot("budget")))
    model.dropdownOpened()
    #expect(!model.busy)
    #expect(model.acceptScanStatus(fixture.snapshot()))
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    model.dropdownClosed()
    #expect(model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
  }

  @Test("One accepted scan publishes all layout additions and removals together")
  func batchesLayoutChanges() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let expected = model.layout
    model.layout.items = [SavedItem(id: "com.apple.transient")]
    var publications: [SavedLayout] = []
    let subscription = model.$layout.dropFirst().sink { publications.append($0) }
    defer { subscription.cancel() }

    let snapshot = fixture.snapshot()
    model.accept(snapshot)
    model.accept(snapshot)

    let discovered = SavedLayout(items: expected.items.map { SavedItem(id: $0.id) })
    #expect(publications == [discovered])
    #expect(model.layout == discovered)
  }

  @Test("An offline item's placement can queue during a move but Forget must wait")
  func forgetDuringPlacement() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let offline = SavedItem(id: "example.offline")
    model.layout.items.append(offline)
    #expect(model.canForget(offline.id))
    #expect(!model.canForget("example.bar"))

    model.setPlacement("example.bar", .dropdown)
    #expect(model.busy && model.canEditPlacement(offline.id))
    #expect(!model.canForget(offline.id))
    model.forget(offline.id)
    #expect(model.layout.items.contains(offline))
  }

  @Test("Suspension before a placement task starts still clears every pending placement")
  func suspensionClearsQueuedPlacement() async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.setPlacement("example.bar", .dropdown)
    #expect(model.busy && !model.pendingPlacementKeys.isEmpty)
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    try await waitUntil { !model.busy }
    #expect(model.pendingPlacementKeys.isEmpty)
    #expect(model.diagnosticsReport().pendingPlacementCount == 0)
  }

  @Test("A queued layout resumes after sleep unless explicit Reveal cancelled it", arguments: [false, true])
  func suspensionKeepsQueuedLayoutRequest(explicitReveal: Bool) async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    scanner.set(fixture.snapshot(complete: false))
    model.reveal()
    model.applySavedLayout()
    #expect(model.busy)
    if explicitReveal { model.reveal() }
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    try await waitUntil { !model.busy }
    model.environmentChanged(NSWorkspace.didWakeNotification.rawValue)
    try await waitUntil { scanner.calls == 1 }
    #expect((model.reapplyNotBefore != nil) == !explicitReveal)
  }

  @Test("Inventory diagnostics retain transitions and permission failures without logging every poll")
  func inventoryHistoryTransitions() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-model-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    #expect(model.acceptScanStatus(fixture.snapshot()))
    #expect(model.acceptScanStatus(fixture.snapshot()))
    #expect(!model.acceptScanStatus(fixture.snapshot(complete: false)))
    #expect(!model.acceptScanStatus(fixture.snapshot(complete: false)))
    #expect(!model.acceptScanStatus(fixture.snapshot(complete: false, windows: nil, permission: .denied)))
    #expect(model.acceptScanStatus(fixture.snapshot()))
    let historyEvents = try await history.read()
    let events = historyEvents.filter { $0.category == .inventory }
    #expect(events.map(\.outcome) == [.completed, .deferred, .deferred, .completed])
    #expect(events.map(\.reason) == [nil, .scanIncomplete, .permissionDenied, nil])
    #expect(events.allSatisfy { $0.category == .inventory && $0.metrics != nil })
    let reveals = historyEvents.filter { $0.category == .concealment }
    #expect(reveals.map(\.reason) == [.inventoryUnavailable])
    #expect(reveals.first?.inventoryFailure?.rawValue == "permissionDenied")
    #expect(model.diagnosticsReport().diagnosticHistoryEnabled)
  }

  @Test("An activation inventory refusal records the readiness stage in local history")
  func activationReadinessRefusalHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-activation-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url)
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    let item = try #require(model.liveItem(Fixture.hidden))
    // Missing native controls make readiness fail before any input can be posted.
    model.native.remove()
    model.activate(item)
    #expect(model.busy)
    try await waitUntil { !model.busy }
    let events = try await history.read().filter { $0.category == .activation }
    #expect(events.map(\.outcome) == [.started, .deferred])
    #expect(events.map(\.reason) == [nil, .inventoryUnavailable])
    let persisted = try await DiagnosticHistory(url: url).read().filter { $0.category == .activation }
    #expect(persisted.map(\.activationRefusal) == [nil, .readiness])
  }

  @Test("Input deferral keeps the activation stage without retrying the click",
    arguments: [NativeMenuActionError.inputNotIdle, .inputInterrupted])
  func deferredActivationStage(_ interruption: NativeMenuActionError) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-input-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url)
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    var attempts = 0
    model.runOperation(revealOnFailure: false, deactivateApp: false,
      diagnosticContext: "activation", activationRefusal: { .delivery }) {
      attempts += 1
      throw interruption
    }
    try await waitUntil { !model.busy }
    _ = try await history.read()
    let events = try await DiagnosticHistory(url: url).read().filter { $0.category == .activation }
    #expect(attempts == 1)
    #expect(events.map(\.outcome) == [.started, .deferred])
    #expect(events.map(\.reason) == [nil, NativeMenuBarController.diagnosticReason(interruption)])
    #expect(events.map(\.activationRefusal) == [nil, .delivery])
  }

  @Test("A healthy dropdown click requests fresh verification after a timeout or an exhausted poll",
    arguments: ["mirror", "budget"])
  func clickDuringSlowDiscovery(_ change: String) async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    let snapshot = TimeoutInventory.snapshot(change)
    if model.acceptScanStatus(snapshot) { model.items = snapshot.items }
    let item = try #require(model.dropdownItems.first)
    model.dropdownOpened()
    #expect(!model.canEdit)
    #expect(model.canApplyLayout == (change == "mirror"))
    #expect(model.dropdownGuidance != L("Checking menu-bar items…"))
    // Stop at native readiness. A refused attempt must surface a failure without posting input.
    model.native.remove()
    var closed = 0
    var failures = 0
    model.closeDropdown = { closed += 1 }
    model.showSettings = { failures += 1 }
    model.activate(item, secondary: change == "budget")
    model.activate(item)
    #expect(model.busy && closed == 1)
    try await waitUntil { !model.busy }
    #expect(failures == 1)
    #expect(model.layout == saved)
  }

  @Test("An exhausted background scan grants no input until the selected source is freshly verified",
    arguments: ["mirror", "budget", "mirrorHidden", "sibling", "stale", "denied"])
  func slowClickRevalidation(_ change: String) async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let item = try #require(model.dropdownItems.first)
    #expect(!model.acceptScanStatus(TimeoutInventory.snapshot("budget")))
    #expect(!model.canApplyLayout && model.canActivate(item))
    var deliveries = 0
    do {
      _ = try await model.prepareActivation(item, prepare: { original, validate in
        try validate(TimeoutInventory.snapshot(change))
        return original
      }, revalidate: { fresh in
        #expect(model.acceptScanStatus(fresh))
        model.items = fresh.items
        model.validateConcealment { _ in false }
      })
      try await AppModel.deliverActivationOnce(activate: { started in
        started()
        deliveries += 1
      }, cleanupUndelivered: { Issue.record("No source was promoted by the fixture") })
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(change != "mirror")
    }
    #expect(deliveries == (change == "mirror" ? 1 : 0))
    #expect(!model.canEdit)
  }

  @Test("A retry cannot bypass permission, recovery, placement, or active-operation checks")
  func activationGates() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let item = try #require(model.dropdownItems.first)
    model.scanComplete = false
    #expect(model.canActivate(item))
    model.permissionGranted = false
    #expect(!model.canActivate(item))
    model.permissionGranted = true
    model.recoveryRequired = true
    #expect(!model.canActivate(item))
    model.recoveryRequired = false
    model.busy = true
    #expect(!model.canActivate(item))
    model.busy = false
    model.layout.items[0].placement = .alwaysHidden
    #expect(!model.canActivate(item))
  }

  enum ActivationChange: CaseIterable {
    case none, row, secondRow, screenNotification, reveal, incompleteScan, replacedOwner, staleGeometry, unrelatedFailure
  }

  @Test("Only a verified change of active row before promotion preserves the click",
    arguments: ActivationChange.allCases)
  func activationFollowsActiveRow(_ change: ActivationChange) async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    let item = try #require(model.liveItem(Fixture.hidden))
    let snapshot = fixture.snapshot(complete: change != .incompleteScan)
    scanner.set(fixture.snapshot())
    let changeRow = try #require(model.native.onMenuBarRowChange)
    var preparations = 0
    var validations = 0
    var deliveries = 0
    model.runOperation(revealOnFailure: false, deactivateApp: false, diagnosticContext: "activation") {
      let prepared = try await model.prepareActivation(item, prepare: { original, validate in
        preparations += 1
        #expect(original == item)
        if (preparations == 1 && change != .none) || change == .secondRow {
          switch change {
          case .screenNotification:
            model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
          case .unrelatedFailure: break
          default:
            // AX discovery switched rows, invalidating the earlier WindowServer read.
            changeRow()
            if change == .reveal { model.reveal() }
          }
          try Task.checkCancellation()
          throw NativeMenuActionError.inventoryUnavailable
        }
        try validate(snapshot)
        return item
      }, revalidate: { fresh in
        validations += 1
        #expect(!model.scanComplete)
        #expect(model.acceptScanStatus(fresh))
        if change == .replacedOwner {
          let old = item.observation
          model.items[0] = IdentityAssessor().classify([RawSourceItemObservation(
            runtimeID: "replacement", processIdentifier: 999, bundleIdentifier: old.bundleIdentifier,
            applicationName: old.applicationName, role: old.role, frame: old.frame, actions: old.actions,
            metadata: old.metadata, observedOrder: old.observedOrder, isOnscreen: false)])[0]
        }
        model.validateConcealment { change == .staleGeometry ? nil : $0.identity.persistentKey == Fixture.hidden }
      })
      #expect(prepared == item)
      try await AppModel.deliverActivationOnce(activate: { started in
        started()
        deliveries += 1
      }, cleanupUndelivered: { Issue.record("No source was promoted by the fixture") })
    }
    try await waitUntil { !model.busy }
    #expect(deliveries == ([.none, .row].contains(change) ? 1 : 0))
    let retried = [.row, .secondRow, .incompleteScan, .replacedOwner, .staleGeometry].contains(change)
    #expect(preparations == (retried ? 2 : 1))
    #expect(validations == ([.row, .replacedOwner, .staleGeometry].contains(change) ? 1 : 0))
    if change == .row {
      #expect(model.lastReveal == nil)
      #expect(model.message == nil)
    }
    if change == .reveal { #expect(model.lastReveal?.reason == .userReveal) }
    if change == .incompleteScan { #expect(model.message == NativeMenuActionError.inventoryUnavailable.localizedDescription) }
  }

  @Test("Incomplete scans record one reason and only clean up a revealed section when needed")
  func repeatedIncompleteScansDuringRecovery() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-reveal-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    let onReveal = model.native.onReveal
    var reveals = 0
    model.native.onReveal = {
      reveals += 1
      onReveal?()
    }
    let incomplete = fixture.snapshot(complete: false, windows: nil)
    for _ in 0..<4 { #expect(!model.acceptScanStatus(incomplete)) }
    let deadline = try #require(model.reapplyNotBefore)
    let firstReveal = try #require(model.lastReveal)
    #expect(!model.concealed && reveals == 1)

    for _ in 0..<3 { #expect(!model.acceptScanStatus(incomplete)) }
    #expect(reveals == 1)
    #expect(model.reapplyNotBefore == deadline && !model.canEdit)

    model.native.reveal(keepBoundaryVisible: true)
    #expect(model.native.hasVisibleBoundary)
    #expect(!model.acceptScanStatus(incomplete))
    #expect(!model.native.hasVisibleBoundary && reveals == 3)
    #expect(model.reapplyNotBefore == deadline)
    #expect(model.lastReveal == firstReveal)

    let events = try await history.read().filter { $0.category == .concealment }
    #expect(events.count == 1)
    #expect(events.first?.inventoryFailure?.rawValue == "scanIncomplete")
  }

  @Test("Automatic layout recovery waits for idle input and a fresh complete inventory")
  func layoutRecoveryWaitsForIdleInput() async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let incomplete = fixture.snapshot(complete: false, windows: nil)
    for _ in 0..<4 { #expect(!model.acceptScanStatus(incomplete)) }
    let retry = try #require(model.reapplyNotBefore)

    try await fixture.waitForStableControls()
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    for _ in 0..<3 {
      #expect(await model.acceptLatest(fixture.snapshot()))
      #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: false))
      #expect(model.reapplyNotBefore == retry)
      #expect(!model.busy)
    }

    #expect(await model.acceptLatest(fixture.snapshot()))
    #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: true))
  }

  @Test("A new verified visible icon during a hidden owner's AX outage does not reveal the section")
  func visibleChangeDuringHiddenTimeout() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot())
    model.concealed = true
    let saved = model.layout
    let observed = model.items
    let frame = ItemFrame(x: 1250, y: 6, width: 24, height: 24)
    let added = StatusWindowState(processIdentifier: 102, windowIdentifier: 102, frame: frame, isOnscreen: true)
    let item = RawSourceItemObservation(runtimeID: "102:0", processIdentifier: 102,
      bundleIdentifier: "example.new", applicationName: nil, role: "AXMenuBarItem", frame: frame,
      actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 2,
      isOnscreen: true, statusWindowIdentifier: 102)
    let windows = fixture.windows + [added]
    let partial = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .incomplete,
      items: IdentityAssessor().classify([observed[1].observation, item]),
      statusWindowRuntimeIDs: Set(windows.map(\.windowIdentifier)), statusWindows: windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 260, inspectedApplicationCount: 3, sourceItemCount: 2,
        incompleteApplicationCount: 1, cannotCompleteApplicationCount: 1,
        firstFailures: [.init(processIdentifier: 100, bundleIdentifier: Fixture.hidden, operation: .message,
          errorCode: AXError.cannotComplete.rawValue, elapsedMilliseconds: 205, budgetExceeded: false)]))
    for _ in 0..<300 { _ = model.acceptScanStatus(partial) }
    #expect(model.concealed)
    #expect(model.reapplyNotBefore == nil)
    #expect(!model.scanComplete && !model.canEdit)
    #expect(model.items == observed && model.layout == saved)
  }

  @Test("An AX timeout with a protected visible window cannot starve saved-layout recovery")
  func protectedTimeoutRecovery() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-timeout-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    model.layout.items.append(SavedItem(id: "example.slow", placement: .dropdown))
    let saved = model.layout
    for _ in 0..<4 { _ = model.acceptScanStatus(fixture.snapshot(complete: false, windows: nil)) }
    let retry = try #require(model.reapplyNotBefore)
    try await fixture.waitForStableControls()
    let partial = TimeoutInventory.snapshot()
    #expect(await model.acceptLatest(partial))
    #expect(!model.scanComplete && !model.canEdit)
    #expect(model.layout == saved)
    #expect(model.canApplyLayout)
    #expect(model.message == nil)
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: false))
    #expect(await model.acceptLatest(TimeoutInventory.snapshot("missing")))
    #expect(!model.canApplyLayout && model.reapplyNotBefore == retry)
    #expect(await model.acceptLatest(partial))
    #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    #expect(!model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    let slow = try #require(model.liveItem("example.slow"))
    #expect(!model.isManageable(slow))
    model.activate(slow)
    #expect(!model.busy)
    model.reveal()
    #expect(await model.acceptLatest(partial))
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    #expect(model.canApplyLayout && !model.canEdit)
    let events = try await history.read().filter { $0.category == .inventory }
    #expect(events.map(\.protectedTimeouts) == [false, true, false, true])
    model.toggleConcealment()
    #expect(model.busy)
    model.reveal()
    try await waitUntil { !model.busy }
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("Cold startup can restore healthy sources and retry just the recovered owner at the same window")
  func protectedTimeoutStartup() async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let slow = "example.slow"
    model.layout.items.append(SavedItem(id: slow, placement: .dropdown))
    let saved = model.layout
    model.items = []
    model.scanComplete = false
    model.concealed = false
    try await fixture.waitForStableControls()
    let partial = TimeoutInventory.snapshot()
    #expect(await model.acceptLatest(partial))
    #expect(model.canApplyLayout && !model.canEdit)
    let healthy = try #require(model.liveItem(Fixture.hidden))
    #expect(model.isManageable(healthy))
    #expect(model.layout == saved)

    let returned = TimeoutInventory.snapshot("actionable").items
    let changes = AppModel.keyedChanges(from: model.items, to: returned)
    model.items = returned
    model.concealed = true
    model.scanComplete = true
    let inspection = NativeMenuBarController.Inspection(setupMessage: nil, items: [
      "100:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
      "102:window:102": .init(behindBoundary: false, isClipped: false, isVerifiedVisible: true)
    ])
    model.repairReturnedHiddenSources(changes, inspection: inspection, hidden: saved.hiddenKeys,
      verifiedVisible: AppModel.verifiedVisibleSourceKeys(returned, inspection: inspection))
    #expect(model.pendingPlacementKeys == [slow])
    #expect(model.concealed && model.layout == saved)
    model.reveal() // Cancel before the queued fixture operation can post input.
    try await waitUntil { !model.busy }
  }

  @Test("An operation's own failed scan records the actual reveal without scheduling recovery",
    arguments: [false, true])
  func operationScanRevealHistory(permissionDenied: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-operation-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    model.busy = true
    let snapshot = fixture.snapshot(complete: false, windows: nil,
      permission: permissionDenied ? .denied : .granted)

    #expect(!model.acceptScanStatus(snapshot))
    #expect(!model.acceptScanStatus(snapshot))

    #expect(model.busy && !model.concealed)
    #expect(model.reapplyNotBefore == nil)
    let events = try await history.read().filter { $0.category == .concealment }
    #expect(events.map(\.reason) == [.inventoryUnavailable])
    #expect(events.map(\.inventoryFailure) == [permissionDenied ? .permissionDenied : .scanIncomplete])
  }

  @Test("Only an unverified new source reveals the layout and records an identity change",
    arguments: [false, true])
  func sourceAdditionRevealHistory(verifiedVisible: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-source-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    let original = model.items
    let observed = IdentityAssessor().classify(original.map(\.observation) + [
      RawSourceItemObservation(runtimeID: "fixture:new", processIdentifier: 102,
        bundleIdentifier: "example.new", applicationName: "Fixture", role: "AXMenuBarItem",
        frame: ItemFrame(x: 1228, y: 6, width: 24, height: 24), actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 2, isOnscreen: verifiedVisible,
        statusWindowIdentifier: 102),
    ])
    let prepared = AppModel.PreparedInventory(observed: observed, statusWindows: fixture.windows,
      changes: AppModel.keyedChanges(from: original, to: observed),
      known: Set(model.layout.items.map(\.id)), hidden: [Fixture.hidden])
    let inspection = NativeMenuBarController.Inspection(setupMessage: nil, items: [
      "fixture:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
      "fixture:1": .init(behindBoundary: false, isClipped: false, isVerifiedVisible: true),
      "fixture:new": .init(behindBoundary: verifiedVisible ? false : nil, isClipped: false,
        isVerifiedVisible: verifiedVisible),
    ])

    model.applyInventory(prepared, inspection: inspection)

    #expect(model.concealed == verifiedVisible)
    #expect((model.reapplyNotBefore != nil) == !verifiedVisible)
    #expect(model.layout.items.first { $0.id == Fixture.hidden }?.placement == .dropdown)
    #expect(model.layout.items.first { $0.id == "example.new" }?.placement == .menuBar)
    let events = try await history.read().filter { $0.category == .concealment }
    #expect(events.map(\.reason) == (verifiedVisible ? [] : [.identityChanged]))
    #expect(events.allSatisfy { $0.inventoryFailure == nil && $0.bundleIdentifier == nil })
  }

  @Test("An ambiguous group stops concealment only for a hidden assignment or confirmed unsafe placement",
    arguments: ["visible", "recovering", "hiddenSibling", "behind", "unknownSide"])
  func ambiguousGroupRecovery(_ scenario: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-group-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    let owner = "example.bar"
    if scenario == "hiddenSibling" {
      model.layout.items.append(SavedItem(id: "\(owner)#w1", placement: .alwaysHidden))
    }
    if scenario == "recovering" {
      model.environmentChanged("fixture")
      try #require(!model.concealed && model.reapplyNotBefore != nil)
    }
    let saved = model.layout
    let original = model.items
    let extra = RawSourceItemObservation(runtimeID: "fixture:2", processIdentifier: 101,
      bundleIdentifier: owner, applicationName: "Fixture", role: "AXMenuBarItem",
      frame: ItemFrame(x: 1230, y: 6, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 2, isOnscreen: true)
    let ambiguous = IdentityAssessor().classify(original.map(\.observation) + [extra])
    func poll(_ observed: [ClassifiedSourceItem]) {
      let prepared = AppModel.PreparedInventory(observed: observed, statusWindows: fixture.windows,
        changes: AppModel.keyedChanges(from: model.items, to: observed),
        known: Set(saved.items.map(\.id)), hidden: saved.hiddenKeys)
      let behind: Bool? = scenario == "unknownSide" ? nil : scenario == "behind"
      model.applyInventory(prepared, inspection: .init(setupMessage: nil, items: [
        "fixture:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
        "fixture:1": .init(behindBoundary: false, isClipped: false, isVerifiedVisible: true),
        "fixture:2": .init(behindBoundary: behind, isClipped: false, isVerifiedVisible: behind == false),
      ]))
    }
    poll(ambiguous)
    #expect(model.liveItem(owner) == nil)
    #expect(model.pendingPlacementKeys.isEmpty && !model.busy)
    if scenario == "visible" || scenario == "recovering" {
      poll(original)
      if scenario == "recovering" {
        #expect(model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
      } else {
        #expect(model.concealed && model.lastReveal == nil)
        #expect(try await history.read().isEmpty)
      }
    } else {
      if scenario != "hiddenSibling" { poll(ambiguous) }
      #expect(!model.concealed)
      let events = try await history.read()
      if scenario == "unknownSide" {
        #expect(events.map(\.reason) == [.geometryUnavailable])
        #expect(model.reapplyNotBefore != nil)
      } else {
        #expect(events.map(\.reason) == [.identityReview])
        #expect(events.map(\.bundleIdentifier) == [owner])
        #expect(model.reapplyNotBefore == nil)
      }
    }
    #expect(model.layout == saved)
  }

  @Test("Local history records actual reveals, not debounce polls or repeated cleanup",
    arguments: ["geometryUnavailable", "identityReview", "userReveal"])
  func revealHistoryTransitions(_ reason: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-reveal-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(diagnosticHistory: history)
    defer { fixture.close() }
    let model = fixture.model
    if reason == "userReveal" {
      model.reveal()
    } else {
      model.validateConcealment { _ in reason == "identityReview" ? true : nil }
      #expect(try await history.read().isEmpty)
      model.validateConcealment { _ in reason == "identityReview" ? true : nil }
    }
    #expect(!model.concealed)
    #expect((model.reapplyNotBefore != nil) == (reason == "geometryUnavailable"))
    model.reveal()
    let events = try await history.read()
    #expect(events.count == 1)
    let event = try #require(events.first)
    #expect(event.category.rawValue == "concealment")
    #expect(event.outcome == .changed)
    #expect(event.reason?.rawValue == reason)
    #expect(event.bundleIdentifier == (reason == "identityReview" ? "example.bar" : nil))
    #expect(event.metrics == nil && event.operationID == nil)
    #expect(try await DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl")).read() == events)
  }

  @Test("Sleep suspends scanning and rejects even complete late inventories")
  func suspensionBlocksInventory() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    let snapshot = fixture.snapshot()
    scanner.set(fixture.snapshot(complete: false))
    let saved = model.layout
    let suspend = try #require(model.native.onSessionSuspend)
    suspend(NSWorkspace.willSleepNotification.rawValue)
    #expect(model.reapplyNotBefore == nil)
    #expect(!model.canEdit)
    // The app delegate receives the same event after the native observer.
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    model.refresh(showProgress: false)
    try await Task.sleep(for: .milliseconds(50))
    #expect(scanner.calls == 0)
    #expect(!model.acceptScanStatus(snapshot))
    #expect(!model.scanComplete)
    #expect(await model.acceptLatest(snapshot) == false)
    #expect(model.layout == saved)
  }

  @Test("Wake waits for session activation and duplicate lifecycle events resume only once")
  func resumeWaitsForActiveSession() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    scanner.set(fixture.snapshot(complete: false))
    let suspend = try #require(model.native.onSessionSuspend)
    suspend(NSWorkspace.willSleepNotification.rawValue)
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    model.environmentChanged(NSWorkspace.sessionDidResignActiveNotification.rawValue)
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    model.environmentChanged(NSWorkspace.didWakeNotification.rawValue)
    model.refresh(showProgress: false)
    try await Task.sleep(for: .milliseconds(50))
    #expect(scanner.calls == 0)
    #expect(model.reapplyNotBefore == nil)
    model.environmentChanged(NSWorkspace.sessionDidBecomeActiveNotification.rawValue)
    try await waitUntil { scanner.calls == 1 }
    let retry = try #require(model.reapplyNotBefore)
    #expect(!model.canEdit && !model.scanComplete)
    model.environmentChanged(NSWorkspace.didWakeNotification.rawValue)
    model.environmentChanged(NSWorkspace.sessionDidBecomeActiveNotification.rawValue)
    #expect(model.reapplyNotBefore == retry)
    #expect(scanner.calls == 1)
  }

  @Test("Explicit Reveal during sleep prevents automatic restoration after wake")
  func explicitRevealCancelsSuspendedRecovery() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    scanner.set(fixture.snapshot(complete: false))
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    model.reveal()
    model.environmentChanged(NSWorkspace.didWakeNotification.rawValue)
    try await waitUntil { scanner.calls == 1 }
    #expect(model.lastReveal?.reason == .userReveal)
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("Display mirror replacement preserves ranked identities while confirmed unsafe placement still reveals")
  func screenChangesPreserveRankedMirrorIdentities() {
    let fixture = Fixture()
    defer { fixture.close() }
    #expect(AppModel.verifyRankedDisplayRecovery(native: fixture.model.native))
  }

  @Test("Ranked siblings need two matching complete sets of replacement windows before editing resumes",
    arguments: ["stable", "incomplete", "changed", "partial", "swapped", "missingBinding",
      "panel", "oldPanel", "unboundPanel", "reusedPanel"])
  func screenChangesConfirmRankedMirrors(_ scenario: String) {
    let fixture = Fixture(diagnosticHistory: DiagnosticHistory(url: nil))
    defer { fixture.close() }
    let model = fixture.model
    func pair(_ id: UInt32, initial: Bool = false) -> [RawSourceItemObservation] {
      let first = !initial && scenario == "partial" ? 200 : id
      let swap = !initial && scenario == "swapped"
      let y = initial ? 6.5 : -356.0
      var rows = [
        boundSource("example.pair", 200, first, -1020, visible: false, y: y, index: swap ? 1 : 0),
        boundSource("example.pair", 200, id + 1, 1200, visible: true, y: y, index: swap ? 0 : 1),
      ]
      if initial ? scenario == "oldPanel" : ["panel", "unboundPanel", "reusedPanel"].contains(scenario) {
        rows.append(RawSourceItemObservation(runtimeID: "panel", processIdentifier: 200,
          bundleIdentifier: "example.pair", applicationName: "Fixture", role: "UnverifiedStatusWindow",
          frame: ItemFrame(x: 1300, y: y, width: 32, height: 24), actions: [],
          metadata: LiveAccessibilityMetadata(), observedOrder: 2, isOnscreen: true,
          statusWindowIdentifier: scenario == "reusedPanel" ? 201 : 450))
      }
      return rows
    }
    let original = IdentityAssessor().classify(pair(200, initial: true))
    model.items = original
    model.layout.items = [SavedItem(id: "example.pair#w0", placement: .dropdown),
      SavedItem(id: "example.pair#w1")]
    let saved = model.layout
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    func poll(_ id: UInt32) {
      fixture.poll(pair(id), missingBinding: ["missingBinding", "unboundPanel"].contains(scenario),
        boundary: ItemFrame(x: -790, y: -356, width: 1922, height: 24))
    }
    poll(300)
    #expect(model.concealed && !model.canEdit && model.items == original)
    if scenario == "incomplete" { #expect(!model.acceptScanStatus(fixture.snapshot(complete: false))) }
    let next: UInt32 = scenario == "changed" ? 400 : 300
    poll(next)
    if !["stable", "panel", "oldPanel"].contains(scenario) {
      #expect(model.concealed && !model.canEdit && model.items == original)
      poll(next)
    }
    if ["partial", "swapped", "missingBinding", "unboundPanel", "reusedPanel"].contains(scenario) {
      #expect(!model.concealed && model.lastReveal?.reason == .identityReview)
    } else {
      #expect(model.canEdit && model.canApplyLayout && model.concealed)
      #expect(model.items.first?.observation.statusWindowIdentifier == next)
      #expect(model.lastReveal == nil)
      #expect(!NativeMenuBarController.preservesSourceIdentity(original: original[0], current: model.items[0]))
    }
    #expect(model.layout == saved && model.pendingPlacementKeys.isEmpty)
  }

  @Test("Display recovery keeps a newly expanded native boundary before the model catches up")
  func screenChangesDuringNativeConcealment() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.concealed = false
    #expect(model.native.verifyDisplayChangeBehavior(afterScreenChange: {
      model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
      guard model.concealed, !model.canEdit else { return false }
      for _ in 0..<6 {
        guard !model.acceptScanStatus(fixture.snapshot(complete: false, windows: nil)),
          model.concealed, model.reapplyNotBefore == nil else { return false }
      }
      return model.lastReveal == nil
    }))
  }

  @Test("Display changes preserve concealment through incomplete scans with recreated mirror windows")
  func screenChangesKeepConcealment() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    #expect(model.concealed)
    #expect(!model.scanComplete && !model.canEdit)
    #expect(model.reapplyNotBefore == nil)
    #expect(model.lastReveal == nil)
    let mirrored = fixture.windows.map { window in
      StatusWindowState(processIdentifier: window.processIdentifier,
        windowIdentifier: window.windowIdentifier + 1000,
        frame: ItemFrame(x: window.frame.x - 700, y: -1692,
          width: window.frame.width, height: 24), isOnscreen: window.isOnscreen)
    }
    for _ in 0..<6 {
      #expect(!model.acceptScanStatus(fixture.snapshot(complete: false, windows: mirrored)))
      #expect(model.concealed)
      #expect(!model.canEdit)
      #expect(model.reapplyNotBefore == nil)
    }
    #expect(model.layout == saved)
    #expect(model.acceptScanStatus(fixture.snapshot()))
    #expect(!model.canEdit && !model.canEditPlacement(Fixture.hidden))
    model.validateConcealment { $0.identity.persistentKey == Fixture.hidden }
    #expect(model.concealed && model.canEdit)
    #expect(model.lastReveal == nil)
  }

  @Test("Display changes retain concealment through unknown geometry and restore ordinary safety after recovery")
  func screenChangesWaitForVerifiedGeometry() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    for _ in 0..<3 {
      #expect(model.acceptScanStatus(fixture.snapshot()))
      model.validateConcealment { _ in nil }
      #expect(model.concealed && !model.canEdit)
      #expect(model.reapplyNotBefore == nil)
    }
    #expect(model.acceptScanStatus(fixture.snapshot()))
    model.validateConcealment { $0.identity.persistentKey == Fixture.hidden }
    #expect(model.concealed && model.canEdit)
    model.validateConcealment { _ in nil }
    model.validateConcealment { _ in nil }
    #expect(!model.concealed)
    #expect(model.lastReveal?.reason == .geometryUnavailable)
  }

  @Test("Display revalidation still reveals confirmed unsafe placement or permission loss", arguments: [false, true])
  func screenChangesKeepConfirmedSafety(permissionLost: Bool) {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    if permissionLost {
      #expect(!model.acceptScanStatus(fixture.snapshot(complete: false, windows: nil, permission: .denied)))
      #expect(!model.concealed)
      #expect(!model.permissionGranted)
    } else {
      #expect(model.acceptScanStatus(fixture.snapshot()))
      model.validateConcealment { _ in true }
      model.validateConcealment { _ in true }
      #expect(!model.concealed)
      #expect(model.lastReveal?.reason == .identityReview)
    }
  }

  @Test("A later active-row switch pauses discovery again after monitor recovery completed")
  func rowChangesKeepConcealmentAfterRecovery() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    #expect(model.acceptScanStatus(fixture.snapshot()))
    model.validateConcealment { $0.identity.persistentKey == Fixture.hidden }
    #expect(model.canEdit)
    let rowChanged = try #require(model.native.onMenuBarRowChange)
    rowChanged()
    let mirrored = fixture.windows.map { window in
      StatusWindowState(processIdentifier: window.processIdentifier,
        windowIdentifier: window.windowIdentifier + 1000,
        frame: ItemFrame(x: window.frame.x - 700, y: -1692,
          width: window.frame.width, height: 24), isOnscreen: window.isOnscreen)
    }
    for _ in 0..<6 {
      #expect(!model.acceptScanStatus(fixture.snapshot(complete: false, windows: mirrored)))
      #expect(model.concealed && !model.canEdit)
      #expect(model.reapplyNotBefore == nil && model.lastReveal == nil)
    }
    #expect(model.layout == saved)
  }

  @Test("A scan switching from a disconnected display rejects the old window snapshot")
  func disconnectedRowRequiresNewScan() {
    let fixture = Fixture()
    defer { fixture.close() }
    // Seed a previous display without changing the Mac's display configuration.
    // The following scan uses the actual primary display through AppModel.accept.
    let previous = (id: CGMainDisplayID() &+ 1, bounds: CGRect(x: 0, y: 0, width: 1600, height: 900))
    #expect(!fixture.model.native.noteInventory(fixture.snapshot(), screens: [previous]))
    checkRowChange(fixture, to: CGDisplayBounds(CGMainDisplayID()))
  }

  @Test("A bound stale visibility bit left of the desktop cannot pin discovery to the previous row",
    arguments: ["stale", "partial", "wrongOwner", "duplicate", "missingPeer", "otherRow", "aligned"])
  func staleFlagDuringRowSwitch(_ scenario: String) {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let screens: [(id: UInt32, bounds: CGRect)] = [
      (1, CGRect(x: 0, y: 0, width: 1728, height: 1117)),
      (2, CGRect(x: 1728, y: scenario == "aligned" ? 0 : -356, width: 1920, height: 1080)),
    ]
    let previous = (id: UInt32(2), bounds: screens[0].bounds)
    #expect(!model.native.noteInventory(fixture.snapshot(), screens: [previous]))
    let x = scenario == "partial" ? -25.0 : -1047.0
    let y = scenario == "otherRow" ? -356.0 : 0
    let row = ItemFrame(x: 0, y: 0, width: 1728, height: 37)
    let stale = boundSource("example.bar", 200, 201, x, visible: true, y: y + 6.5)
    let peer = boundSource("example.peer", 101, 101, 1200, visible: true)
    let copy = StatusWindowState(processIdentifier: scenario == "wrongOwner" ? 202 : 200,
      windowIdentifier: 201, frame: ItemFrame(x: x, y: y, width: 32, height: 37), isOnscreen: true)
    var windows = [copy]
    if scenario == "duplicate" { windows.append(copy) }
    if scenario != "missingPeer" {
      windows.append(StatusWindowState(processIdentifier: 101, windowIdentifier: 101,
        frame: ItemFrame(x: 1200, y: 0, width: 32, height: 37), isOnscreen: true, menuBarRow: row))
    }
    let snapshot = InventorySnapshot(capturedAt: Date(), permission: .granted,
      items: IdentityAssessor().classify([stale, peer]), statusWindows: windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: 2))
    let changed = model.native.noteInventory(snapshot, screens: screens)
    #expect(changed == (scenario == "stale"))
    #expect(model.concealed && model.pendingPlacementKeys.isEmpty)
    #expect(model.canEdit == !changed)
  }

  @Test("A complete row-switch scan cannot verify its older WindowServer snapshot",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_MULTIDISPLAY_TESTS"] == "1"))
  func completeRowChangeRequiresNewScan() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    #expect(!fixture.model.native.noteInventory(fixture.snapshot()))
    let secondScreen = try #require(NSScreen.screens.first { screen in
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
      return !CGDisplayBounds(number.uint32Value).contains(CGPoint(x: 1200, y: 6))
    })
    let display = try #require(secondScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
    checkRowChange(fixture, to: CGDisplayBounds(display.uint32Value))
  }

  private func checkRowChange(_ fixture: Fixture, to bounds: CGRect) {
    let model = fixture.model
    let saved = model.layout
    let original = model.items
    let migrated = IdentityAssessor().classify(model.items.enumerated().map { index, item in
      let old = item.observation
      return RawSourceItemObservation(runtimeID: old.runtimeID, processIdentifier: old.processIdentifier,
        bundleIdentifier: old.bundleIdentifier, applicationName: old.applicationName, role: old.role,
        frame: ItemFrame(x: bounds.midX + Double(index * 30), y: bounds.minY + 6,
          width: 24, height: 24), actions: old.actions, metadata: old.metadata,
        observedOrder: old.observedOrder, isOnscreen: old.isOnscreen,
        statusWindowIdentifier: UInt32(old.processIdentifier) + 1000)
    })
    let oldWindows = fixture.windows
    model.accept(InventorySnapshot(capturedAt: Date(), permission: .granted,
      completeness: .complete, items: migrated, statusWindows: oldWindows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 2, sourceItemCount: migrated.count)))
    #expect(model.items == original)
    #expect(model.concealed && !model.canEdit)
    let newWindows = migrated.map { item in
      StatusWindowState(processIdentifier: item.observation.processIdentifier,
        windowIdentifier: item.observation.statusWindowIdentifier!, frame: item.observation.frame!,
        isOnscreen: item.observation.isOnscreen == true)
    }
    for _ in 0..<6 {
      #expect(!model.acceptScanStatus(fixture.snapshot(complete: false, windows: newWindows)))
      #expect(model.concealed && !model.canEdit)
    }
    #expect(model.acceptScanStatus(fixture.snapshot(complete: true, windows: newWindows)))
    model.validateConcealment { $0.identity.persistentKey == Fixture.hidden }
    #expect(model.concealed && model.canEdit)
    #expect(model.layout == saved && model.lastReveal == nil)
  }

  @Test("A display-change watchdog retains hiding with no remaining old window baseline")
  func screenChangesKeepSlowDiscoveryConcealed() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    scanner.set(fixture.snapshot(complete: false, windows: nil))
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    model.refresh(showProgress: false)
    try await waitUntil { scanner.calls == 1 }
    await model.handleSlowInventory()
    #expect(model.concealed && !model.canEdit)
    #expect(model.reapplyNotBefore == nil && model.lastReveal == nil)
    #expect(model.layout == saved)
  }

  @Test("Explicit Reveal ends display revalidation and a canceled background scan cannot rehide")
  func screenChangesRespectRevealDuringDiscovery() async throws {
    let scanner = HeldConcealmentScanner()
    defer { scanner.release() }
    let fixture = Fixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    let original = model.items
    scanner.set(fixture.snapshot())
    model.refresh(showProgress: false)
    try await waitUntil { scanner.calls == 1 }
    model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
    #expect(!model.scanning)
    model.reveal()
    await model.handleSlowInventory()
    #expect(!model.concealed)
    #expect(model.lastReveal?.reason == .userReveal)
    #expect(model.reapplyNotBefore == nil)
    #expect(model.items == original)
  }

  @Test("Diagnostics snapshot preserves scheduled recovery and its original event")
  func diagnosticsPreservesRecovery() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.environmentChanged("fixture")
    let event = try #require(model.lastReveal)
    let retry = try #require(model.reapplyNotBefore)
    let saved = model.layout
    let observed = model.items
    let report = model.diagnosticsReport()
    #expect(report.lastReveal == event)
    #expect(event.reason == .environmentChange)
    #expect(report.reapplyNotBefore == retry)
    #expect(!report.concealed && !report.busy)
    #expect(report.hiddenSourceRepairs.isEmpty)
    #expect(model.diagnosticsReport() == report)
    #expect(model.lastReveal == event && model.reapplyNotBefore == retry)
    #expect(model.layout == saved && model.items == observed)
    model.reveal()
    #expect(model.lastReveal?.reason == .userReveal)
    #expect(model.diagnosticsReport().reapplyNotBefore == nil)
  }

  @Test("Diagnostics preserves original failure through native cleanup and Settings reveal")
  func diagnosticsPreservesFailure() async {
    let fixture = Fixture()
    defer { fixture.close() }
    #expect(await AppModel.verifyLaunchRecoveryBehavior(native: fixture.model.native))
  }

  @Test("Slow AX discovery keeps a verified unchanged native section hidden and pauses editing")
  func slowDiscoveryRetainsVerifiedConcealment() async throws {
    let scanner = HeldConcealmentScanner()
    let metadata = HeldSourceMetadata()
    defer { scanner.release(); metadata.release() }
    let fixture = Fixture(scanner: scanner, sourceStatusSnapshot: metadata.read)
    defer { fixture.close() }
    try await beginSlowScan(fixture, scanner: scanner, metadata: metadata)
    await fixture.model.handleSlowInventory()
    #expect(fixture.model.concealed)
    #expect(!fixture.model.scanComplete)
    #expect(!fixture.model.canEdit)
    #expect(fixture.model.message == NativeMenuActionError.inventoryUnavailable.localizedDescription)
    #expect(fixture.model.reapplyNotBefore == nil)
    #expect(metadata.calls == 1)
    scanner.release()
    try await waitUntil { fixture.model.scanComplete }
    #expect(fixture.model.canEdit)
    #expect(fixture.model.message == nil)
  }

  @Test("An expired AX result is discarded before adoption and uses fresh full-window proof",
    arguments: [false, true])
  func expiredInventoryRequiresFreshNativeProof(changed: Bool) async throws {
    let metadata = HeldSourceMetadata()
    let fixture = Fixture(sourceStatusSnapshot: metadata.read)
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot())
    model.concealed = true
    let original = model.items
    let saved = model.layout
    let observation = try #require(original.first).observation
    let replacement = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "999:0",
      processIdentifier: 999, bundleIdentifier: observation.bundleIdentifier,
      applicationName: observation.applicationName, role: observation.role,
      frame: ItemFrame(x: 1300, y: 6, width: 24, height: 24), actions: ["AXPress"],
      metadata: observation.metadata, observedOrder: 0, isOnscreen: true, statusWindowIdentifier: 999)])
    metadata.set(fixture.windows + (changed ? [StatusWindowState(processIdentifier: 999,
      windowIdentifier: 999, frame: ItemFrame(x: 1400, y: 6, width: 24, height: 24), isOnscreen: true)] : []))
    let stale = InventorySnapshot(capturedAt: .distantPast, permission: .granted,
      completeness: .complete, items: replacement, statusWindows: fixture.windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 4000, inspectedApplicationCount: 2, sourceItemCount: replacement.count))
    let accepted = await model.acceptLatest(stale)
    #expect(!accepted)
    #expect(model.concealed == !changed)
    #expect(!model.scanComplete)
    #expect(!model.canEdit)
    #expect(model.items == original)
    #expect(model.layout == saved)
    #expect(metadata.calls == 1)
    #expect((model.reapplyNotBefore != nil) == changed)
  }

  @Test("Slow discovery still reveals for changed, missing, late, or permission-denied evidence",
    arguments: ["changed", "missing", "late", "permission"])
  func slowDiscoveryRejectsUnverifiedSources(_ condition: String) async throws {
    let scanner = HeldConcealmentScanner()
    let metadata = HeldSourceMetadata(blocked: condition == "late")
    defer { scanner.release(); metadata.release() }
    final class Permission { var granted = true }
    let permission = Permission()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traynook-slow-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = DiagnosticHistory(url: directory.appendingPathComponent("history.jsonl"))
    let fixture = Fixture(scanner: scanner, diagnosticHistory: history, sourceStatusSnapshot: metadata.read,
      currentPermission: { permission.granted })
    defer { fixture.close() }
    try await beginSlowScan(fixture, scanner: scanner, metadata: metadata)
    if condition == "changed" {
      metadata.set(fixture.windows + [StatusWindowState(processIdentifier: 999, windowIdentifier: 999,
        frame: ItemFrame(x: 1400, y: 6, width: 24, height: 24), isOnscreen: true)])
    } else if condition == "missing" { metadata.set(nil) }
    else if condition == "permission" { permission.granted = false }
    await fixture.model.handleSlowInventory()
    #expect(!fixture.model.concealed)
    #expect(!fixture.model.canEdit)
    #expect(fixture.model.reapplyNotBefore != nil)
    if condition == "permission" { #expect(!fixture.model.permissionGranted) }
    let reveals = try await history.read().filter { $0.category == .concealment && $0.reason == .inventoryUnavailable }
    #expect(reveals.count == 1)
    let reveal = try #require(reveals.first)
    let expected: [String: DiagnosticHistory.ConcealmentRefusal] = [
      "changed": .windowSetChanged, "missing": .sourcesUnavailable, "late": .sourcesUnavailable,
    ]
    #expect(reveal.concealmentRefusal == expected[condition])
  }

  @Test("Late watchdog evidence cannot change Reveal, shutdown, or a newer accepted inventory",
    arguments: ["reveal", "stop", "newer"])
  func slowDiscoveryDiscardsInvalidatedEvidence(_ change: String) async throws {
    let scanner = HeldConcealmentScanner()
    let metadata = HeldSourceMetadata(blocked: true)
    defer { scanner.release(); metadata.release() }
    let fixture = Fixture(scanner: scanner, sourceStatusSnapshot: metadata.read)
    defer { fixture.close() }
    try await beginSlowScan(fixture, scanner: scanner, metadata: metadata)
    let pending = Task { await fixture.model.handleSlowInventory() }
    try await waitUntil { metadata.calls == 1 }
    if change == "stop" { fixture.model.stop() }
    else if change == "reveal" { fixture.model.reveal() }
    else { fixture.model.accept(fixture.snapshot()) }
    fixture.model.message = "authoritative newer state"
    metadata.release()
    await pending.value
    #expect(fixture.model.message == "authoritative newer state")
    #expect(fixture.model.reapplyNotBefore == nil)
    #expect(!fixture.model.concealed)
  }

  private func beginSlowScan(_ fixture: Fixture, scanner: HeldConcealmentScanner,
    metadata: HeldSourceMetadata) async throws {
    fixture.model.reveal()
    try await fixture.waitForStableControls()
    let baseline = fixture.snapshot()
    fixture.model.accept(baseline)
    fixture.model.concealed = true
    scanner.set(baseline)
    metadata.set(fixture.windows)
    fixture.model.refresh(showProgress: false)
    try await waitUntil { scanner.calls == 1 }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    try #require(condition(), "The controlled discovery operation did not reach its expected state.")
  }

  @Test("Changing unrelated panels cannot exhaust verified concealment during AX failures")
  func unrelatedPanelsKeepConcealment() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let own = ProcessInfo.processInfo.processIdentifier
    func states(panel: CGRect? = nil) throws -> [StatusWindowState] {
      var metadata: [[String: Any]] = fixture.windows.map { window in
        [kCGWindowLayer as String: Int(CGWindowLevelForKey(.statusWindow)),
         kCGWindowOwnerPID as String: Int(window.processIdentifier),
         kCGWindowNumber as String: Int(window.windowIdentifier),
         kCGWindowIsOnscreen as String: window.isOnscreen,
         kCGWindowBounds as String: CGRect(x: window.frame.x, y: window.frame.y,
           width: window.frame.width, height: window.frame.height).dictionaryRepresentation]
      }
      metadata.append([kCGWindowLayer as String: Int(CGWindowLevelForKey(.statusWindow)),
        kCGWindowOwnerPID as String: Int(own), kCGWindowNumber as String: 9000,
        kCGWindowIsOnscreen as String: true,
        kCGWindowBounds as String: CGRect(x: 1500, y: 0, width: 24, height: 37).dictionaryRepresentation])
      if let panel {
        metadata.append([kCGWindowLayer as String: Int(CGWindowLevelForKey(.statusWindow)),
          kCGWindowOwnerPID as String: 100, kCGWindowNumber as String: 9001,
          kCGWindowIsOnscreen as String: true, kCGWindowBounds as String: panel.dictionaryRepresentation])
      }
      let windows = try #require(statusWindowObservations(in: metadata))
      return StatusWindowInventory(windows: windows, metadata: metadata,
        displays: [CGRect(x: 0, y: 0, width: 1728, height: 1117)]).concealmentStates
    }
    model.accept(fixture.snapshot(complete: true, windows: try states()))
    model.concealed = true
    let saved = model.layout
    for panel: CGRect? in [CGRect(x: 24, y: 19, width: 1680, height: 1079),
      CGRect(x: 400, y: 400, width: 400, height: 200), nil] {
      for _ in 0..<4 {
        #expect(!model.acceptScanStatus(fixture.snapshot(complete: false, windows: try states(panel: panel))))
        #expect(model.concealed)
        #expect(model.reapplyNotBefore == nil)
        #expect(model.layout == saved)
      }
    }
  }

  @Test("Only a verified Menu Bar relaunch beyond the divider gets a selective move",
    arguments: ["relaunch", "restart", "recreated", "recreatedMirror", "expiredMirror", "sameWindow",
      "slowPeer", "displayChanged", "displayPending",
      "unsettledDisplay", "dropdown", "visibleAgain", "windowChanged", "visibleMirror", "unknown"])
  func menuBarRelaunchBehindDivider(_ scenario: String) async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    if scenario == "unknown" { model.layout.items.removeLast() }
    let saved = model.layout
    let peer = try #require(model.items.first)
    var previous = scenario == "restart" ? model.items : [peer]
    func poll(visible: Bool = false, window: UInt32 = 200, settled: Bool = true, mirror: Bool = false) {
      let x = visible ? 1200.0 : -1031.0
      let returned = RawSourceItemObservation(runtimeID: "200:0", processIdentifier: 200,
        bundleIdentifier: "example.bar", applicationName: "Fixture", role: "AXMenuBarItem",
        frame: ItemFrame(x: x, y: 6.5, width: 34, height: 24), actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 1, isOnscreen: visible, statusWindowIdentifier: window)
      let observed = IdentityAssessor().classify([peer.observation, returned])
      let windows = [fixture.windows[0],
        StatusWindowState(processIdentifier: 200, windowIdentifier: window,
          frame: ItemFrame(x: x, y: 0, width: 34, height: 37), isOnscreen: visible),
        StatusWindowState(processIdentifier: 200, windowIdentifier: 201,
          frame: ItemFrame(x: 2000, y: -356, width: 34, height: 24), isOnscreen: scenario == "visibleMirror" || mirror,
          menuBarRow: mirror ? ItemFrame(x: 1728, y: -356, width: 1920, height: 24) : nil)]
      let prepared = AppModel.PreparedInventory(observed: observed, statusWindows: windows,
        changes: AppModel.keyedChanges(from: previous, to: observed),
        known: Set(saved.items.map(\.id)), hidden: saved.hiddenKeys)
      let inspection = NativeMenuBarController.Inspection(setupMessage: nil, items: [
        "fixture:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
        "200:0": .init(behindBoundary: false, isClipped: false, isVerifiedVisible: visible),
      ], expandedBoundary: ItemFrame(x: -790, y: 7.5, width: 1922, height: 22))
      model.applyInventory(prepared, inspection: settled ? inspection : .init(setupMessage: nil, items: [:]))
      if settled { previous = observed }
    }
    func changeDisplay() {
      model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
      #expect(model.acceptScanStatus(fixture.snapshot()))
      #expect(!model.canEdit)
    }
    let waiting = ["dropdown", "visibleAgain", "windowChanged", "displayPending"].contains(scenario)
    if waiting { model.dropdownOpened() }
    if scenario == "recreated" { poll(visible: true, window: 199) }
    if ["recreatedMirror", "expiredMirror"].contains(scenario) {
      poll(visible: true, window: 199)
      poll(mirror: true)
      #expect(model.concealed && model.pendingPlacementKeys.isEmpty)
      let bar = try #require(saved.items.last)
      #expect(model.placementMismatch(bar))
      if scenario == "expiredMirror" {
        model.repairReturnedHiddenSources([], inspection: .init(setupMessage: nil, items: [:]),
          hidden: saved.hiddenKeys, verifiedVisible: [], now: .distantFuture)
        poll()
        #expect(model.placementMismatch(bar))
        #expect(model.pendingPlacementKeys.isEmpty && model.diagnosticsReport().hiddenSourceRepairs.isEmpty)
        #expect(model.layout == saved && model.concealed)
        return
      }
    }
    if scenario == "sameWindow" { poll(visible: true) }
    if scenario == "displayChanged" { changeDisplay() }
    if scenario == "unsettledDisplay" {
      model.items = previous
      changeDisplay()
      poll(settled: false)
      #expect(model.concealed && !model.canEdit)
      #expect(model.items == previous && model.pendingPlacementKeys.isEmpty)
      #expect(model.acceptScanStatus(fixture.snapshot()))
    }
    if scenario == "slowPeer" {
      #expect(model.acceptScanStatus(TimeoutInventory.snapshot()))
      #expect(model.usingProtectedTimeouts)
    }
    poll()
    if scenario == "slowPeer" {
      #expect(model.concealed && model.pendingPlacementKeys.isEmpty)
      #expect(model.diagnosticsReport().hiddenSourceRepairs.first?.attempts == 0)
      #expect(model.acceptScanStatus(fixture.snapshot()))
      poll()
    }
    if scenario == "sameWindow" {
      #expect(model.concealed && model.pendingPlacementKeys.isEmpty)
      #expect(model.diagnosticsReport().hiddenSourceRepairs.isEmpty)
      return
    }
    if ["visibleMirror", "unknown"].contains(scenario) {
      #expect(!model.concealed && model.reapplyNotBefore != nil)
      #expect(model.pendingPlacementKeys.isEmpty)
      return
    }
    #expect(model.concealed)
    if waiting {
      #expect(model.pendingPlacementKeys.isEmpty)
      #expect(model.diagnosticsReport().hiddenSourceRepairs.first?.attempts == 0)
      model.dropdownClosed()
      if scenario == "displayPending" { changeDisplay() }
      let visible = scenario == "visibleAgain"
      poll(visible: visible, window: ["windowChanged", "displayPending"].contains(scenario) ? 202 : 200)
      if scenario == "windowChanged" || visible {
        #expect(model.concealed == visible)
        #expect(model.pendingPlacementKeys.isEmpty)
        #expect(model.diagnosticsReport().hiddenSourceRepairs.isEmpty)
        return
      }
    }
    #expect(model.concealed)
    #expect(model.reapplyNotBefore == nil)
    #expect(model.pendingPlacementKeys == ["example.bar"])
    #expect(model.diagnosticsReport().automaticPlacementBundles == ["example.bar"])
    #expect(model.layout == saved)
    model.reveal()
    await Task.yield()
  }

  private func boundSource(_ name: String, _ pid: Int32, _ id: UInt32, _ x: Double, visible: Bool,
    y: Double = 6.5, index: Int = 0) -> RawSourceItemObservation {
    RawSourceItemObservation(runtimeID: "\(pid):\(index)", processIdentifier: pid, bundleIdentifier: name,
      applicationName: "Fixture", role: "AXMenuBarItem", frame: ItemFrame(x: x, y: y, width: 32, height: 24),
      actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
      isOnscreen: visible, statusWindowIdentifier: id)
  }

  @Test("A hidden app may finish launching after the poll that identified its new window",
    arguments: ["flagOnly", "geometry", "alwaysHidden", "expired", "reveal", "established"])
  func delayedHiddenReturn(_ scenario: String) {
    let fixture = Fixture(diagnosticHistory: DiagnosticHistory(url: nil))
    let model = fixture.model
    defer { model.reveal(); fixture.close() }
    if scenario == "alwaysHidden" { model.layout.place(Fixture.hidden, in: .alwaysHidden) }
    let saved = model.layout
    let peer = boundSource("example.bar", 101, 101, 1300, visible: true)
    let first = boundSource(Fixture.hidden, 200, 201, scenario == "geometry" ? -1040 : 1210, visible: false)
    let visible = boundSource(Fixture.hidden, 200, 201, 1210, visible: true)
    if scenario == "established" { model.items = IdentityAssessor().classify([first, peer]) }
    fixture.poll([first, peer])
    #expect(model.concealed && model.pendingPlacementKeys.isEmpty)
    if scenario == "expired" {
      model.repairReturnedHiddenSources([], inspection: .init(setupMessage: nil, items: [:]),
        hidden: saved.hiddenKeys, verifiedVisible: [], now: .distantFuture)
    }
    if scenario == "reveal" { model.reveal(); model.concealed = true }
    fixture.poll([visible, peer])
    let shouldMove = !["expired", "reveal", "established"].contains(scenario)
    #expect(model.pendingPlacementKeys == (shouldMove ? [Fixture.hidden] : []))
    #expect(model.concealed && model.layout == saved)
  }

  @Test("A visible copy on another measured row invalidates Hidden until the copy disappears")
  func visibleMirrorInvalidatesConcealment() throws {
    let fixture = Fixture(diagnosticHistory: DiagnosticHistory(url: nil))
    defer { fixture.close() }
    let model = fixture.model
    let hidden = boundSource(Fixture.hidden, 100, 100, -1020, visible: false)
    let saved = try #require(model.layout.items.first)
    let other = ItemFrame(x: 1728, y: -356, width: 1920, height: 24)
    func poll(_ row: ItemFrame?, width: Double = 32, visible: Bool = true, id: UInt32 = 102, pid: Int32 = 100) {
      let window = StatusWindowState(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: 1830, y: -356, width: width, height: 24), isOnscreen: visible, menuBarRow: row)
      fixture.poll([hidden], extra: [window])
    }
    poll(nil)
    #expect(!model.placementMismatch(saved))
    poll(other, width: 36)
    #expect(!model.placementMismatch(saved))
    for _ in 0..<4 {
      poll(other)
      #expect(model.placementMismatch(saved))
      #expect(model.status(for: saved) == L("Currently in Menu Bar — retry placement"))
      #expect(model.concealed && model.pendingPlacementKeys.isEmpty && model.lastReveal == nil)
    }
    poll(nil)
    #expect(model.placementMismatch(saved))
    #expect(model.concealed && model.pendingPlacementKeys.isEmpty)
    poll(other, width: 36)
    #expect(model.placementMismatch(saved))
    poll(nil, id: 103)
    #expect(!model.placementMismatch(saved))
    poll(other)
    poll(nil, pid: 101)
    #expect(!model.placementMismatch(saved))
    poll(other)
    poll(nil, visible: false)
    #expect(!model.placementMismatch(saved))
    #expect(model.status(for: saved) == L("Hidden — available in dropdown"))
  }

  @Test("A visible hidden-app restart queues only that source without revealing other icons")
  func returnedHiddenSourceQueuesIndividualRepair() async throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let original = model.items
    let source = try #require(original.first)
    let old = source.observation
    let returned = try #require(IdentityAssessor().classify([RawSourceItemObservation(
      runtimeID: "200:0", processIdentifier: 200, bundleIdentifier: old.bundleIdentifier,
      applicationName: old.applicationName, role: old.role,
      frame: ItemFrame(x: 1300, y: 6, width: 24, height: 24), actions: ["AXPress"],
      metadata: old.metadata, observedOrder: old.observedOrder, isOnscreen: true,
      statusWindowIdentifier: 200)]).first)
    let changes = AppModel.keyedChanges(from: original, to: [returned] + original.dropFirst())
    model.items = [returned] + original.dropFirst()
    let saved = model.layout
    let inspection = NativeMenuBarController.Inspection(setupMessage: nil,
      items: [returned.observation.runtimeID: .init(behindBoundary: false,
        isClipped: false, isVerifiedVisible: true)])
    model.repairReturnedHiddenSources(changes, inspection: inspection, hidden: saved.hiddenKeys,
      verifiedVisible: AppModel.verifiedVisibleSourceKeys(model.items, inspection: inspection))
    #expect(model.pendingPlacementKeys == [Fixture.hidden])
    #expect(model.concealed)
    #expect(model.layout == saved)
    let diagnostics = model.diagnosticsReport()
    #expect(diagnostics.pendingPlacementCount == 1 && diagnostics.automaticPlacementCount == 1)
    #expect(diagnostics.pendingPlacementBundles == [Fixture.hidden])
    #expect(diagnostics.hiddenSourceRepairs.first?.attempts == 0)
    #expect(model.diagnosticsReport() == diagnostics)
    #expect(model.pendingPlacementKeys == [Fixture.hidden] && model.concealed)
    // Cancel before the queued task can perform native work; this is a scheduling check.
    model.reveal()
    await Task.yield()
  }

  @Test("Repeated incomplete reads keep an unchanged native section concealed")
  func unchangedWindowsStayConcealed() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let initial = fixture.snapshot()
    model.accept(initial)
    model.concealed = true
    let saved = model.layout
    let observed = model.items

    for _ in 0..<8 {
      #expect(!model.acceptScanStatus(fixture.snapshot(complete: false)))
      #expect(model.concealed)
      #expect(!model.scanComplete)
      #expect(!model.canEdit)
      #expect(model.reapplyNotBefore == nil)
      #expect(model.layout == saved)
      #expect(model.items == observed)
    }

    #expect(model.acceptScanStatus(initial))
    #expect(model.canEdit)
    #expect(model.concealed)
  }

  @Test("Only visible windows from the single late AX owner preserve concealment",
    arguments: ["visible", "offscreen", "unrelatedSibling"])
  func lateUnresponsiveSourceDoesNotRevealExistingIcons(_ change: String) throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.layout.items.append(SavedItem(id: "example.late", placement: .dropdown))
    model.accept(fixture.snapshot())
    model.concealed = true
    let saved = model.layout
    let observed = model.items
    let isOnscreen = change != "offscreen"
    let retainConcealment = change == "visible"
    let lateWindow = StatusWindowState(processIdentifier: 102, windowIdentifier: 102,
      frame: ItemFrame(x: isOnscreen ? 1250 : -200, y: 6, width: 24, height: 24),
      isOnscreen: isOnscreen)
    var windows = fixture.windows + [lateWindow]
    if change == "unrelatedSibling" {
      let owner = try #require(fixture.windows.first).processIdentifier
      windows.append(StatusWindowState(processIdentifier: owner, windowIdentifier: 103,
        frame: ItemFrame(x: 1274, y: 6, width: 24, height: 24), isOnscreen: true))
    }
    let metrics = ScanMetrics(durationMilliseconds: 205, inspectedApplicationCount: 3,
      sourceItemCount: observed.count, incompleteApplicationCount: 1, cannotCompleteApplicationCount: 1,
      firstFailures: [AccessibilityScanFailure(processIdentifier: 102, bundleIdentifier: "example.late",
        operation: .message, errorCode: -25204, elapsedMilliseconds: 205, budgetExceeded: false)])
    let incomplete = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .incomplete,
      items: [], statusWindows: windows, warnings: [], metrics: metrics)

    for _ in 0..<5 { #expect(!model.acceptScanStatus(incomplete)) }

    #expect(model.concealed == retainConcealment)
    #expect(!model.canEdit)
    #expect((model.reapplyNotBefore == nil) == retainConcealment)
    #expect(model.layout == saved)
    #expect(model.items == observed)
  }

  @Test("A timed-out Menu Bar source can change while the hidden section stays verified",
    arguments: ["resize", "replace", "hiddenBecomesVisible", "hiddenMovesRight",
      "unverifiedOffscreenWindow", "hiddenSiblingResize", "hiddenSiblingReplace"])
  func existingUnresponsiveMenuBarSource(_ change: String) {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let hidden = fixture.windows[0]
    let visible = fixture.windows[1]
    model.accept(fixture.snapshot())
    model.concealed = true
    if change == "hiddenSiblingResize" || change == "hiddenSiblingReplace" {
      model.layout.items.append(SavedItem(id: "example.bar#w1", placement: .dropdown))
    }
    let saved = model.layout
    let observed = model.items
    let mustRetain = change == "resize" || change == "replace"
    let keepsVisibleWindow = change == "resize" || change == "hiddenSiblingResize"
    let currentHidden = StatusWindowState(processIdentifier: hidden.processIdentifier,
      windowIdentifier: hidden.windowIdentifier,
      frame: ItemFrame(x: change == "hiddenMovesRight" ? -90 : hidden.frame.x,
        y: hidden.frame.y, width: hidden.frame.width, height: hidden.frame.height),
      isOnscreen: change == "hiddenBecomesVisible")
    let currentVisible = StatusWindowState(processIdentifier: visible.processIdentifier,
      windowIdentifier: keepsVisibleWindow ? visible.windowIdentifier : 102,
      frame: ItemFrame(x: 1190, y: 6, width: 34, height: 24),
      isOnscreen: change != "unverifiedOffscreenWindow")
    let metrics = ScanMetrics(durationMilliseconds: 205, inspectedApplicationCount: 2,
      sourceItemCount: observed.count, incompleteApplicationCount: 1, cannotCompleteApplicationCount: 1,
      firstFailures: [AccessibilityScanFailure(processIdentifier: visible.processIdentifier,
        bundleIdentifier: "example.bar", operation: .message, errorCode: AXError.cannotComplete.rawValue,
        elapsedMilliseconds: 205, budgetExceeded: false)])
    let incomplete = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .incomplete,
      items: [], statusWindows: [currentHidden, currentVisible], warnings: [], metrics: metrics)

    for _ in 0..<5 { #expect(!model.acceptScanStatus(incomplete)) }

    #expect(model.concealed == mustRetain)
    #expect(!model.canEdit)
    #expect((model.reapplyNotBefore == nil) == mustRetain)
    #expect(model.layout == saved)
    #expect(model.items == observed)
  }

  @Test("The startup baseline tracks the expanded separator and rejects unverified visibility changes")
  func startupBaselineRequiresVerifiedWindowBindings() {
    let hidden = StatusWindowState(processIdentifier: 100, windowIdentifier: 101,
      frame: ItemFrame(x: 1100, y: 6, width: 24, height: 24), isOnscreen: true)
    let visible = StatusWindowState(processIdentifier: 102, windowIdentifier: 103,
      frame: ItemFrame(x: 1200, y: 6, width: 24, height: 24), isOnscreen: true)
    let moved = StatusWindowState(processIdentifier: 100, windowIdentifier: 101,
      frame: ItemFrame(x: -100, y: 6, width: 24, height: 24), isOnscreen: false)
    let before = [hidden, visible]
    let after = [moved, visible]
    let items = IdentityAssessor().classify(before.map { window in
      RawSourceItemObservation(runtimeID: "\(window.windowIdentifier)",
        processIdentifier: window.processIdentifier, bundleIdentifier: "example.\(window.windowIdentifier)",
        applicationName: "Fixture", role: "AXMenuBarItem", frame: window.frame, actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0,
        isOnscreen: window.isOnscreen, statusWindowIdentifier: window.windowIdentifier)
    })
    let concealedSources = ["example.101": Int32(100)]

    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: after,
      items: items, concealedSources: concealedSources) == after)
    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: after,
      items: items, concealedSources: [:]) == nil)
    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: [hidden, visible],
      items: items, concealedSources: concealedSources) == nil)
    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: [moved],
      items: items, concealedSources: concealedSources) == nil)
    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: after,
      items: items, concealedSources: ["example.101": 100, "example.missing": 100]) == nil)
  }

  @Test("Changed or unavailable native windows still require scan recovery",
    arguments: ["added", "moved", "owner", "visibility", "missing", "permission", "stale"])
  func changedWindowsRecover(_ change: String) {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot())
    model.concealed = true
    let saved = model.layout
    let observed = model.items
    var windows = fixture.windows
    let first = windows[0]
    switch change {
    case "added": windows.append(StatusWindowState(processIdentifier: 102, windowIdentifier: 102,
      frame: ItemFrame(x: 1250, y: 6, width: 24, height: 24), isOnscreen: true))
    case "moved": windows[0] = StatusWindowState(processIdentifier: first.processIdentifier,
      windowIdentifier: first.windowIdentifier,
      frame: ItemFrame(x: -200, y: 6, width: 24, height: 24), isOnscreen: first.isOnscreen)
    case "owner": windows[0] = StatusWindowState(processIdentifier: 999,
      windowIdentifier: first.windowIdentifier, frame: first.frame, isOnscreen: first.isOnscreen)
    case "visibility": windows[0] = StatusWindowState(processIdentifier: first.processIdentifier,
      windowIdentifier: first.windowIdentifier, frame: first.frame, isOnscreen: !first.isOnscreen)
    default: break
    }
    let snapshot = fixture.snapshot(complete: false, windows: change == "missing" ? nil : windows,
      permission: change == "permission" ? .denied : .granted,
      capturedAt: change == "stale" ? .distantPast : Date())
    for _ in 0..<4 { #expect(!model.acceptScanStatus(snapshot)) }
    #expect(!model.concealed)
    #expect(!model.canEdit)
    #expect(model.layout == saved)
    #expect(model.items == observed)
    #expect(model.reapplyNotBefore != nil)
  }

  @Test("Reveal invalidates the previously verified native windows")
  func revealInvalidatesWindowBaseline() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot())
    model.reveal()
    model.concealed = true
    for _ in 0..<4 { #expect(!model.acceptScanStatus(fixture.snapshot(complete: false))) }
    #expect(!model.concealed)
  }

  @Test("An unverified concealment scan cannot become a stable-window baseline")
  func unsafeGeometryStillRecovers() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot())
    model.concealed = true
    model.validateConcealment { _ in nil }
    for _ in 0..<4 { #expect(!model.acceptScanStatus(fixture.snapshot(complete: false))) }
    #expect(!model.concealed)
    #expect(model.reapplyNotBefore != nil)
  }

  @Test("Malformed Accessibility geometry reaches safety recovery without crashing diagnostics")
  func malformedGeometryRecovers() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    let original = try #require(model.items.first).observation
    for component in 0..<4 {
      for value in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, Double(Int.max)] {
        model.reveal()
        model.concealed = true
        var geometry: [Double] = [-100, 6, 24, 24]
        geometry[component] = value
        model.items[0] = try #require(IdentityAssessor().classify([
          RawSourceItemObservation(runtimeID: original.runtimeID, processIdentifier: original.processIdentifier,
            bundleIdentifier: original.bundleIdentifier, applicationName: original.applicationName,
            role: original.role,
            frame: ItemFrame(x: geometry[0], y: geometry[1], width: geometry[2], height: geometry[3]),
            actions: original.actions, metadata: original.metadata, observedOrder: original.observedOrder)
        ]).first)

        model.validateConcealment { $0.identity.persistentKey == Fixture.hidden ? nil : false }
        model.validateConcealment { $0.identity.persistentKey == Fixture.hidden ? nil : false }
        #expect(!model.concealed)
        #expect(model.reapplyNotBefore != nil)
        #expect(model.layout == saved)
      }
    }
  }

  @Test("Two polls during a visible menu-bar Command-drag keep hidden peers concealed")
  func commandDragKeepsPeersConcealed() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    let boundary = ItemFrame(x: -620, y: 7.5, width: 1730, height: 22)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    func poll(x: Double, y: Double, commandDrag: Bool) {
      let frame = ItemFrame(x: x, y: y, width: 36, height: 24)
      let bar = RawSourceItemObservation(runtimeID: "fixture:1", processIdentifier: 101,
        bundleIdentifier: "example.bar", applicationName: "Fixture", role: "AXMenuBarItem",
        frame: frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 1,
        isOnscreen: true, statusWindowIdentifier: 101)
      model.items = IdentityAssessor().classify([model.items[0].observation, bar])
      model.validateConcealment { item in
        if item.identity.persistentKey == Fixture.hidden { return true }
        return NativeMenuBarController.observedHiddenSide(of: item.observation, boundary: boundary,
          safeFrame: safe, commandDrag: commandDrag)
      }
    }
    poll(x: 1157, y: -1.5, commandDrag: true)
    poll(x: 1137, y: -5.5, commandDrag: true)
    #expect(model.concealed)
    // The sample straddling mouse-up can still contain the lifted frame.
    poll(x: 1137, y: -5.5, commandDrag: false)
    poll(x: 1137, y: 6.5, commandDrag: false)
    #expect(model.concealed)
    #expect(model.reapplyNotBefore == nil)
    #expect(model.lastReveal == nil)
    #expect(model.layout == saved)
  }

  @Test("Two scans with unknown geometry reveal temporarily and retain saved-layout recovery")
  func unknownGeometryRecovers() throws {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout

    var reads = 0
    model.validateConcealment { _ in reads += 1; return nil }
    #expect(model.concealed)
    #expect(model.reapplyNotBefore == nil)
    #expect(reads == model.items.count)

    let beforeReveal = Date()
    model.validateConcealment { _ in nil }
    #expect(!model.concealed)
    let retry = try #require(model.reapplyNotBefore)
    #expect(retry >= beforeReveal.addingTimeInterval(3))
    #expect(model.layout == saved)

    model.reveal()
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("A safe scan clears a single unknown-geometry observation")
  func safeScanResetsDebounce() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model

    model.validateConcealment { _ in nil }
    model.validateConcealment { $0.identity.persistentKey == Fixture.hidden }
    model.validateConcealment { _ in nil }
    #expect(model.concealed)
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("An unrelated observation cannot confirm a new misplaced window",
    arguments: ["unknown", "differentWindow", "differentProcess", "reveal"])
  func unrelatedUnsafeScans(_ scenario: String) {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    func bar(_ pid: Int32, _ window: UInt32) -> ClassifiedSourceItem {
      IdentityAssessor().classify([boundSource("example.bar", pid, window, -1100, visible: false)])[0]
    }
    model.items[1] = bar(101, 11)
    if scenario == "unknown" {
      model.validateConcealment { $0.identity.persistentKey == Fixture.hidden ? nil : false }
    } else {
      model.validateConcealment { _ in true }
    }
    if scenario == "differentWindow" { model.items[1] = bar(101, 12) }
    if scenario == "differentProcess" { model.items[1] = bar(102, 11) }
    if scenario == "reveal" { model.reveal(); model.concealed = true }
    model.validateConcealment { _ in true }
    #expect(model.concealed)
    model.validateConcealment { _ in true }
    #expect(!model.concealed && model.lastReveal?.reason == .identityReview)
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("Continuously changing unverified bindings trigger bounded temporary recovery")
  func alternatingUnsafeScans() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model
    for window in UInt32(11)...13 {
      model.items[1] = IdentityAssessor().classify([boundSource("example.bar", 101, window, -1100, visible: false)])[0]
      model.validateConcealment { _ in true }
    }
    #expect(!model.concealed && model.lastReveal?.reason == .geometryUnavailable)
    #expect(model.reapplyNotBefore != nil)
  }

  @Test("A pending move to Menu Bar can remain behind the separator until its turn",
    arguments: ["same", "deferred", "paused", "deferredReplacement", "replaced", "unknown", "peer"])
  func pendingMenuBarMove(_ scenario: String) {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.reveal(); fixture.close() }
    let source = boundSource(Fixture.hidden, 100, 100, -1020, visible: false)
    model.items[0] = IdentityAssessor().classify([source])[0]
    model.setPlacement(Fixture.hidden, .menuBar)
    #expect(model.pendingPlacementKeys.contains(Fixture.hidden))
    if ["replaced", "deferredReplacement"].contains(scenario) {
      model.items[0] = IdentityAssessor().classify([
        boundSource(Fixture.hidden, 100, 104, -1020, visible: false)
      ])[0]
    }
    if ["deferred", "paused", "deferredReplacement"].contains(scenario) {
      model.deferPendingPlacements()
      if scenario == "paused" { model.togglePlacementPause() }
      #expect(model.pendingPlacementKeys.isEmpty)
      #expect(model.deferredPlacements.requests[Fixture.hidden]?.source.observation.statusWindowIdentifier == 100)
    }
    for _ in 0..<2 {
      model.validateConcealment {
        if $0.identity.persistentKey == Fixture.hidden { return scenario == "unknown" ? nil : true }
        return scenario == "peer"
      }
    }
    #expect(model.concealed == ["same", "deferred", "paused"].contains(scenario))
    if scenario == "unknown" { #expect(model.lastReveal?.reason == .geometryUnavailable) }
    if ["replaced", "peer", "deferredReplacement"].contains(scenario) {
      #expect(model.lastReveal?.reason == .identityReview)
    }
  }

  @Test("A confirmed unassigned or protected source behind the boundary stays revealed for review")
  func confirmedUnsafeSourceDoesNotRecover() {
    for protected in [false, true] {
      let fixture = Fixture()
      defer { fixture.close() }
      let model = fixture.model
      if protected {
        let original = model.items[1]
        model.items[1] = ClassifiedSourceItem(observation: original.observation,
          identity: original.identity,
          manageability: ManageabilityAssessment(status: .protected, reason: "fixture"))
        model.layout.items[1].placement = .dropdown
      }

      for _ in 0..<2 { model.validateConcealment { _ in true } }
      #expect(!model.concealed)
      #expect(model.reapplyNotBefore == nil)
    }
  }

  @Test("Confirmed unsafe placement wins over unknown geometry in the same scan")
  func confirmedUnsafePlacementWins() {
    let fixture = Fixture()
    defer { fixture.close() }
    let model = fixture.model

    for _ in 0..<2 {
      model.validateConcealment { $0.identity.persistentKey == Fixture.hidden ? nil : true }
    }
    #expect(!model.concealed)
    #expect(model.reapplyNotBefore == nil)
    #expect(model.message == "An unassigned or protected item is behind the separator. Items have been revealed.")
  }
}

@MainActor
private final class Fixture {
  static let hidden = "example.hidden"
  let model: AppModel
  private let launcher: NSStatusItem
  private let preferenceKeys: [String]
  private let previousPreferences: [String: Any]

  func poll(_ sources: [RawSourceItemObservation], extra: [StatusWindowState] = [], missingBinding: Bool = false,
    boundary: ItemFrame = ItemFrame(x: -790, y: 7.5, width: 1922, height: 22)) {
    let observed = IdentityAssessor().classify(sources)
    var windows = sources.map {
      StatusWindowState(processIdentifier: $0.processIdentifier, windowIdentifier: $0.statusWindowIdentifier!,
        frame: $0.frame!, isOnscreen: $0.isOnscreen == true)
    }
    if missingBinding { windows.removeLast() }
    let prepared = AppModel.PreparedInventory(observed: observed, statusWindows: windows + extra,
      changes: AppModel.keyedChanges(from: model.items, to: observed),
      known: Set(model.layout.items.map(\.id)), hidden: model.layout.hiddenKeys)
    var states = [String: NativeMenuBarController.ItemInspection]()
    for source in sources {
      let visible = source.isOnscreen == true
      states[source.runtimeID] = .init(behindBoundary: !visible, isClipped: !visible && source.frame!.x >= 0,
        isVerifiedVisible: visible)
    }
    model.scanComplete = true
    model.applyInventory(prepared, inspection: .init(setupMessage: nil, items: states, expandedBoundary: boundary))
  }

  // AppKit still creates and removes mirrored launcher windows after the fixture
  // hides its controls. Settle them before testing an unrelated inventory change.
  func waitForStableControls() async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while true {
      try await Task.sleep(for: .milliseconds(50))
      switch await model.native.inspectLatest([]) {
      case .success: return
      case .failure(let failure):
        guard failure.refusal == .environmentChanged, ContinuousClock.now < deadline else { throw failure }
      }
    }
  }

  var windows: [StatusWindowState] {
    model.items.map { item in
      StatusWindowState(processIdentifier: item.observation.processIdentifier,
        windowIdentifier: UInt32(item.observation.processIdentifier), frame: item.observation.frame!,
        isOnscreen: item.observation.isOnscreen == true)
    }
  }

  func snapshot(complete: Bool = true) -> InventorySnapshot {
    snapshot(complete: complete, windows: windows)
  }

  func snapshot(complete: Bool, windows: [StatusWindowState]?,
    permission: AccessibilityPermissionStatus = .granted, capturedAt: Date = Date()) -> InventorySnapshot {
    InventorySnapshot(capturedAt: capturedAt, permission: permission,
      completeness: complete ? .complete : .incomplete, items: complete ? model.items : [],
      statusWindowRuntimeIDs: Set((windows ?? []).map(\.windowIdentifier)), statusWindows: windows,
      warnings: complete ? [] : ["Fixture app did not respond"],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 2,
        sourceItemCount: complete ? model.items.count : 0))
  }

  init(scanner: any InventoryScanning = AccessibilityInventoryScanner(),
    diagnosticHistory: DiagnosticHistory = .shared,
    sourceStatusSnapshot: @escaping @Sendable () -> [StatusWindowState]? = AccessibilityInventoryScanner.sourceStatusSnapshot,
    currentPermission: @escaping @MainActor () -> Bool = { true }) {
    NSApplication.shared.setActivationPolicy(.accessory)
    preferenceKeys = ["TrayNookLauncher", "TrayNook.HiddenBoundary"].flatMap { name in
      ["NSStatusItem Preferred Position \(name)", "NSStatusItem Visible \(name)",
       "NSStatusItem VisibleCC \(name)"]
    }
    let defaults = UserDefaults.standard
    previousPreferences = Dictionary(uniqueKeysWithValues: preferenceKeys.compactMap { key in
      defaults.object(forKey: key).map { (key, $0) }
    })
    launcher = NSStatusBar.system.statusItem(withLength: 0)
    launcher.isVisible = false
    model = AppModel(native: NativeMenuBarController(launcher: launcher), store: nil,
      currentAccessibilityPermission: currentPermission, inventoryScanner: scanner,
      diagnosticHistory: diagnosticHistory,
      sourceStatusSnapshot: sourceStatusSnapshot)
    launcher.isVisible = false
    model.permissionGranted = true
    model.scanComplete = true
    model.layout.items = [SavedItem(id: Self.hidden, placement: .dropdown), SavedItem(id: "example.bar")]
    model.items = IdentityAssessor().classify(model.layout.items.enumerated().map { index, saved in
      RawSourceItemObservation(runtimeID: "fixture:\(index)", processIdentifier: Int32(100 + index),
        bundleIdentifier: saved.id, applicationName: saved.id, role: "AXMenuBarItem",
        frame: ItemFrame(x: index == 0 ? -100 : 1200, y: 6, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
        isOnscreen: index != 0)
    })
    model.concealed = true
  }

  func close() {
    model.stop()
    NativeMenuBarController.removePreservingPosition(launcher)
    let defaults = UserDefaults.standard
    for key in preferenceKeys {
      if let value = previousPreferences[key] { defaults.set(value, forKey: key) }
      else { defaults.removeObject(forKey: key) }
    }
    defaults.synchronize()
  }
}

private final class HeldConcealmentScanner: InventoryScanning, @unchecked Sendable {
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private var count = 0
  private var result: InventorySnapshot?
  var calls: Int { lock.withLock { count } }
  func set(_ snapshot: InventorySnapshot) { lock.withLock { result = snapshot } }
  func release() { gate.signal() }
  func scan(promptForPermission: Bool) -> InventorySnapshot {
    lock.withLock { count += 1 }
    gate.wait()
    return lock.withLock { result! }
  }
}

private final class HeldSourceMetadata: @unchecked Sendable {
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private let blocked: Bool
  private var count = 0
  private var result: [StatusWindowState]?
  init(blocked: Bool = false) { self.blocked = blocked }
  var calls: Int { lock.withLock { count } }
  func set(_ windows: [StatusWindowState]?) { lock.withLock { result = windows } }
  func release() { gate.signal() }
  func read() -> [StatusWindowState]? {
    let snapshot = lock.withLock { count += 1; return result }
    if blocked { gate.wait() }
    return snapshot
  }
}
