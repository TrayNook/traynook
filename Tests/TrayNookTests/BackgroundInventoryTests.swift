import AppKit
import InventoryIdentityCore
import ServiceManagement
import Testing

@testable import TrayNook

@Suite("Background inventory acceptance", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct BackgroundInventoryTests {
  @Test("The first granted scan can restore the saved layout without waiting for another poll")
  func firstGrantedScan() async throws {
    let fixture = try await InventoryFixture(acceptBaseline: false)
    defer { fixture.close() }
    let model = fixture.model
    try #require(!model.permissionGranted && !model.canApplyLayout)
    fixture.load.release()
    let accepted = await model.acceptLatest(InventoryFixture.snapshot())
    #expect(accepted)
    #expect(model.permissionGranted)
    #expect(model.canApplyLayout && model.canEdit)
    #expect(model.items.compactMap(\.identity.persistentKey) == ["example.baseline"])
  }

  @Test("An interrupted edit waits for one fresh scan of the same hidden owner and a native inspection",
    arguments: ["recovered", "background", "otherTab", "again", "changed", "cancelled", "revoked", "stale",
      "leftTab", "sibling", "alreadyDisabled"])
  func editingTimeout(_ scenario: String) async throws {
    let frame = ItemFrame(x: -1000, y: 0, width: 24, height: 24)
    let window = StatusWindowState(processIdentifier: 100, windowIdentifier: 103, frame: frame, isOnscreen: false)
    let bundle = "example.baseline"
    let fixture = try await InventoryFixture(sourceWindows: [
      WindowMetadata(id: 103, pid: 100, frame: CGRect(x: -1000, y: 0, width: 24, height: 24), isVisible: false)
    ])
    defer { fixture.close() }
    let model = fixture.model
    model.settingsIsKey = { scenario != "background" }
    if scenario == "otherTab" { model.selectedTab = 1 }
    func snapshot(failed: Bool = false, changed: Bool = false, stale: Bool = false,
      sibling: Bool = false) -> InventorySnapshot {
      let items = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "100:0",
        processIdentifier: 100, bundleIdentifier: bundle, applicationName: nil, role: "AXMenuBarItem",
        frame: frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0,
        isOnscreen: false, statusWindowIdentifier: 103)])
      let failure = AccessibilityScanFailure(processIdentifier: 100, bundleIdentifier: bundle,
        operation: .message, errorCode: AXError.cannotComplete.rawValue,
        elapsedMilliseconds: 350, budgetExceeded: false)
      return InventorySnapshot(capturedAt: stale ? .distantPast : Date(), permission: .granted,
        completeness: failed ? .incomplete : .complete, items: failed ? [] : (sibling ? items + items : items),
        statusWindows: changed ? [] : [window], warnings: [],
        metrics: ScanMetrics(durationMilliseconds: failed ? 410 : 55, inspectedApplicationCount: 1,
          sourceItemCount: failed ? 0 : 1, incompleteApplicationCount: failed ? 1 : 0,
          cannotCompleteApplicationCount: failed ? 1 : 0, firstFailures: failed ? [failure] : []))
    }
    model.accept(snapshot())
    model.concealed = true
    let saved = model.layout
    try #require(model.canEdit)
    if scenario == "alreadyDisabled" { model.scanComplete = false }
    let partial = snapshot(failed: true)
    var reads = 0
    fixture.load.release()
    _ = await model.acceptLatest(partial) {
      reads += 1
      #expect(!model.canEdit)
      if scenario == "cancelled" { model.reveal(keepingVisible: true) }
      if scenario == "revoked" { fixture.permission.granted = false }
      if scenario == "leftTab" { model.selectedTab = 1 }
      return snapshot(failed: scenario == "again", changed: scenario == "changed",
        stale: scenario == "stale", sibling: scenario == "sibling")
    }
    #expect(reads == (["background", "otherTab", "alreadyDisabled"].contains(scenario) ? 0 : 1))
    #expect(fixture.load.calls == (scenario == "recovered" ? 1 : 0))
    #expect(model.canEdit == (scenario == "recovered"))
    #expect(model.layout == saved)
    if scenario == "revoked" { #expect(!model.permissionGranted && !model.concealed) }
    if scenario == "cancelled" { #expect(!model.resumesOnOpen && !model.concealed) }
  }

  private let unverifiedInventoryRevealMessage =
    L("Menu-bar inventory could not be verified. Items are revealed until a fresh scan completes.")

  @Test("A missing menu bar window gets one complete rescan without publishing stale inventory",
    arguments: ["settled", "persistent", "cancelled", "revoked"])
  func missingWindowDuringReturn(_ scenario: String) async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    let baseline = model.items
    func missingWindow() -> InventorySnapshot {
      let raw = RawSourceItemObservation(runtimeID: "missing", processIdentifier: 100,
        bundleIdentifier: "example.baseline", applicationName: nil, role: "AXMenuBarItem",
        frame: ItemFrame(x: -1897, y: 6.5, width: 24, height: 24), actions: ["AXPress"],
        metadata: .init(), observedOrder: 0, isOnscreen: false, statusWindowIdentifier: UInt32.max - 1)
      return InventorySnapshot(capturedAt: Date(), permission: .granted,
        items: IdentityAssessor().classify([raw]), warnings: [],
        metrics: .init(durationMilliseconds: 10, inspectedApplicationCount: 1, sourceItemCount: 1))
    }
    var rescans = 0
    let pending = Task {
      await model.acceptLatest(missingWindow()) {
        rescans += 1
        #expect(!model.canEdit && model.items == baseline && model.concealed)
        if scenario == "cancelled" { model.reveal() }
        if scenario == "revoked" { fixture.permission.granted = false }
        return scenario == "persistent" ? missingWindow() : InventoryFixture.snapshot()
      }
    }
    try await waitUntil { fixture.load.calls == 1 }
    // The test uses compact controls. Simulate concealment after preparation
    // synchronizes the model with the native controls on each scan.
    model.concealed = true
    fixture.load.release()
    if scenario == "settled" || scenario == "persistent" {
      try await waitUntil { fixture.load.calls == 2 }
      model.concealed = true
      fixture.load.release()
    }
    _ = await pending.value
    #expect(rescans == 1)
    #expect(model.layout == saved)
    #expect(model.concealed == (scenario == "settled"))
    #expect(model.permissionGranted == (scenario != "revoked"))
    if scenario == "cancelled" { #expect(model.lastReveal?.reason == .userReveal) }
    if scenario == "persistent" {
      try await expectRevealCause(in: fixture, equals: "nativeInspectionUnavailable",
        inspectionRefusal: "windowMissing")
    }
  }

  @Test("A transient horizontal relayout after a visibility mismatch needs fresh full-window proof",
    arguments: ["settled", "persistent", "visiblePeer", "changedOwner", "lostPermission", "newPoll", "cancelled",
      "shiftedControls", "shiftedWithVisiblePeer"])
  func visibilityRelayout(_ scenario: String) async throws {
    let shiftedControls = scenario.hasPrefix("shifted")
    let expectNewPoll = scenario == "newPoll" || scenario == "shiftedControls"
    let visiblePeer = scenario == "visiblePeer" || scenario == "shiftedWithVisiblePeer"
    let control = "com.apple.controlcenter"
    let frame = ItemFrame(x: 1240, y: 0, width: 32, height: 24)
    let off = StatusWindowState(processIdentifier: 102, windowIdentifier: 102, frame: frame, isOnscreen: false)
    let shifted = StatusWindowState(processIdentifier: 102, windowIdentifier: 102,
      frame: ItemFrame(x: 1244, y: 0, width: 32, height: 24), isOnscreen: false)
    let peer = StatusWindowState(processIdentifier: 100, windowIdentifier: 103,
      frame: ItemFrame(x: -1000, y: 0, width: 24, height: 24), isOnscreen: false)
    func snapshot(onscreen: Bool, replacement: [StatusWindowState]? = nil) -> InventorySnapshot {
      let windows = replacement ?? [StatusWindowState(processIdentifier: 102, windowIdentifier: 102, frame: frame,
        isOnscreen: onscreen), peer]
      let items = IdentityAssessor().classify(windows.enumerated().map { index, window in
        RawSourceItemObservation(runtimeID: "\(window.processIdentifier):0", processIdentifier: window.processIdentifier,
          bundleIdentifier: index == 0 ? control : "example.baseline", applicationName: nil, role: "AXMenuBarItem",
          frame: window.frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
          isOnscreen: window.isOnscreen, statusWindowIdentifier: window.windowIdentifier)
      })
      return InventorySnapshot(capturedAt: Date(), permission: .granted, items: items, statusWindows: windows,
        warnings: [], metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: 2))
    }
    let changed = StatusWindowState(processIdentifier: scenario == "changedOwner" ? 101 : 100,
      windowIdentifier: 103, frame: peer.frame, isOnscreen: visiblePeer)
    let recovered = [off, peer]
    let reads = SourceReadSequence([[shifted, changed], scenario == "persistent" ? [shifted, peer] : recovered])
    let fixture = try await InventoryFixture(sourceWindows: [
      WindowMetadata(id: 102, pid: 102, frame: CGRect(x: 1240, y: 0, width: 32, height: 24), isVisible: false),
      WindowMetadata(id: 103, pid: 100, frame: CGRect(x: -1000, y: 0, width: 24, height: 24), isVisible: false),
    ], sourceStatusSnapshot: reads.next)
    defer { fixture.close() }
    let model = fixture.model
    model.accept(snapshot(onscreen: expectNewPoll))
    let saved = model.layout
    let scan = snapshot(onscreen: true)
    var rescans = 0
    let pending = Task {
      await model.acceptLatest(scan) {
        rescans += 1
        if scenario == "cancelled" { model.reveal() }
        guard visiblePeer || expectNewPoll || scenario == "changedOwner" || scenario == "cancelled" else { return nil }
        return snapshot(onscreen: false, replacement: [shifted, changed])
      }
    }
    try await waitUntil { fixture.load.calls == 1 }
    model.concealed = true
    // A changed AppKit control frame invalidates inspection before the
    // visibility mismatch in the very same read can be reported.
    if shiftedControls { try await fixture.resizeLauncher() }
    let rejectedReads = shiftedControls ? 1 : 2
    fixture.load.release(rejectedReads)
    if expectNewPoll {
      // The fixture uses compact controls, so simulate the concealed state
      // again after the second poll synchronizes it with the native model.
      try await waitUntil { fixture.load.calls == rejectedReads + 1 }
      model.concealed = true
      fixture.load.release()
      #expect(await pending.value)
      #expect(rescans == 1 && reads.count == 0 && fixture.load.calls == rejectedReads + 1)
      #expect(model.concealed && model.reapplyNotBefore == nil && model.layout == saved)
      #expect(model.items.first?.observation.frame == shifted.frame)
      #expect(try await fixture.history.read().allSatisfy { $0.category != .concealment })
      return
    }
    if scenario == "cancelled" {
      #expect(await pending.value == false)
      #expect(rescans == 1 && reads.count == 0 && fixture.load.calls == 2)
      #expect(!model.concealed && model.reapplyNotBefore == nil && model.lastReveal?.reason == .userReveal)
      return
    }
    if scenario == "lostPermission" {
      try await waitUntil { reads.count == 1 }
      fixture.permission.granted = false
    }
    #expect(await pending.value == false)
    #expect(rescans == 1)
    #expect(fixture.load.calls == rejectedReads)
    #expect(model.concealed == (scenario == "settled"))
    #expect(!model.canEdit && model.layout == saved && model.pendingPlacementKeys.isEmpty)
    #expect(reads.count == (["settled", "persistent"].contains(scenario) ? 2 : 1))
    _ = try await fixture.history.read()
    let events = try await DiagnosticHistory(url: fixture.history.url).read().filter { $0.category == .concealment }
    #expect(events.count == (scenario == "settled" ? 0 : 1))
    if scenario == "lostPermission" { #expect(events.first?.inventoryFailure == .permissionDenied) }
    if scenario == "persistent" {
      #expect(events.first?.concealmentGeometry == .init(change: .horizontal, changedWindows: 1,
        includesOnscreen: false, controlCenterOnly: true, exceedsOnePoint: true))
    }
    if visiblePeer || scenario == "changedOwner" {
      #expect(events.first?.concealmentGeometry?.change == .identityOrVisibility)
      #expect(events.first?.concealmentGeometry?.controlCenterOnly == false)
    }
  }

  @Test("A visibility refusal records the changed owner and direction from the rejected inspection")
  func visibilityChangeHistory() async throws {
    let windows = try #require(TimeoutInventory.snapshot().statusWindows).map { window in
      WindowMetadata(id: window.windowIdentifier, pid: window.processIdentifier,
        frame: CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height),
        isVisible: window.processIdentifier != 102)
    }
    let fixture = try await InventoryFixture(sourceWindows: windows)
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    let pending = Task { await model.acceptLatest(TimeoutInventory.snapshot()) }
    try await waitUntil { fixture.load.calls == 1 }
    model.concealed = true
    fixture.load.release()
    #expect(await pending.value == false)
    #expect(!model.concealed && !model.canApplyLayout && model.reapplyNotBefore != nil)
    #expect(model.layout == saved)
    #expect(fixture.load.calls == 1)
    try await expectRevealCause(in: fixture, equals: "nativeInspectionUnavailable",
      inspectionRefusal: "visibilityChanged")
    let url = try #require(fixture.history.url)
    let events = try await DiagnosticHistory(url: url).read()
    let reveal = try #require(events.first { $0.category == .concealment })
    #expect(reveal.bundleIdentifier == "example.slow")
    #expect(reveal.nativeVisibilityChange == .becameOffscreen)
    #expect(reveal.concealmentRefusal == .baselineUnavailable)
  }

  @Test("Metadata timeouts reveal safely, preserve the layout, and allow a later healthy inventory",
    arguments: [false, true])
  func metadataTimeoutRecovers(concealed: Bool) async throws {
    let fixture = try await InventoryFixture(metadataTimeout: .milliseconds(100))
    defer { fixture.close() }
    let model = fixture.model
    let saved = model.layout
    let originalItems = model.items
    let blocked = fixture.begin(extra: "example.obsolete")
    try await waitUntil { fixture.load.calls == 1 }
    model.concealed = concealed
    #expect(try await finish(blocked) == false)
    #expect(!model.concealed)
    #expect(!model.scanComplete)
    #expect(!model.canEdit)
    #expect((model.reapplyNotBefore != nil) == concealed)
    #expect(model.message == (concealed ? unverifiedInventoryRevealMessage
      : NativeMenuActionError.inventoryUnavailable.localizedDescription))
    #expect(model.layout == saved)
    #expect(model.items == originalItems)
    try await expectRevealCause(in: fixture, equals: concealed ? "nativeInspectionUnavailable" : nil,
      inspectionRefusal: "metadataUnavailable")

    model.native.reveal(keepBoundaryVisible: true)
    let queued = fixture.begin(extra: "example.also-obsolete")
    #expect(try await finish(queued) == false)
    #expect(fixture.load.calls == 1)
    #expect(model.layout == saved)
    #expect(model.items == originalItems)

    fixture.load.release()
    try await waitUntil { fixture.load.completed == 1 }
    model.native.reveal(keepBoundaryVisible: true)
    let healthy = fixture.begin(extra: "example.arrived")
    try await waitUntil { fixture.load.calls == 2 }
    #expect(!model.scanComplete)
    #expect(!model.canEdit)
    fixture.load.release()
    #expect(try await finish(healthy))
    #expect(model.canEdit)
    #expect(model.message == nil)
    #expect(model.liveItem("example.arrived") != nil)
    #expect(model.layout.items.first { $0.id == "example.baseline" }?.placement == .dropdown)
  }

  @Test("Expired or future-dated inventories never request metadata or replace the accepted layout",
    arguments: [false, true], [Date.distantPast, Date.distantFuture])
  func expiredInventoryIsDiscardedBeforeInspection(concealed: Bool, capturedAt: Date) async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let saved = fixture.model.layout
    let originalItems = fixture.model.items
    fixture.model.concealed = concealed
    let expired = fixture.begin(extra: "example.obsolete", capturedAt: capturedAt)
    #expect(try await finish(expired) == false)
    #expect(fixture.load.calls == 0)
    #expect(fixture.model.items == originalItems)
    #expect(fixture.model.layout == saved)
    #expect(!fixture.model.concealed)
    #expect(!fixture.model.scanComplete)
    #expect(!fixture.model.canEdit)
    #expect((fixture.model.reapplyNotBefore != nil) == concealed)
    #expect(fixture.model.message == (concealed ? unverifiedInventoryRevealMessage
      : NativeMenuActionError.inventoryUnavailable.localizedDescription))
    try await expectRevealCause(in: fixture, equals: concealed ? "staleSnapshot" : nil)
  }

  @Test("A delayed read publishes neither new items nor layout until its result is accepted")
  func publishesOnlyAfterCompletion() async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let originalLayout = fixture.model.layout
    let originalItems = fixture.model.items
    let pending = fixture.begin(extra: "example.arrived")
    try await waitUntil { fixture.load.calls == 1 }
    #expect(fixture.model.layout == originalLayout)
    #expect(fixture.model.items == originalItems)
    fixture.load.release()
    #expect(try await finish(pending))
    #expect(fixture.model.items.contains { $0.identity.persistentKey == "example.arrived" })
    #expect(fixture.model.layout.items.contains { $0.id == "example.arrived" && $0.placement == .menuBar })
  }

  enum Invalidation: CaseIterable, Sendable { case layoutEdit, reveal, permission, stop }

  @Test("User and lifecycle changes discard an in-flight inventory", arguments: Invalidation.allCases)
  func discardsInvalidatedResults(_ reason: Invalidation) async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let originalItems = fixture.model.items
    let pending = fixture.begin(extra: "example.obsolete")
    try await waitUntil { fixture.load.calls == 1 }
    switch reason {
    case .layoutEdit: fixture.model.setRowCapacity(7)
    case .reveal: fixture.model.reveal()
    case .permission: fixture.model.permissionGranted = false
    case .stop: fixture.model.stop()
    }
    let authoritativeLayout = fixture.model.layout
    if reason == .reveal || reason == .stop {
      #expect(try await finish(pending) == false,
        "Reveal and shutdown must finish without waiting for the blocking C call.")
      #expect(fixture.load.completed == 0)
    }
    fixture.load.release()
    #expect(try await finish(pending) == false)
    #expect(fixture.model.items == originalItems)
    #expect(fixture.model.layout == authoritativeLayout)
    #expect(fixture.model.reapplyNotBefore == nil)
    if reason == .permission { #expect(!fixture.model.permissionGranted) }
  }

  @Test("Permission lost during the query is rechecked before publishing")
  func rechecksCurrentPermission() async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let originalLayout = fixture.model.layout
    let originalItems = fixture.model.items
    let pending = fixture.begin(extra: "example.obsolete")
    try await waitUntil { fixture.load.calls == 1 }
    fixture.permission.granted = false
    fixture.load.release()
    #expect(try await finish(pending), "The permission-denied state itself must be accepted.")
    #expect(!fixture.model.permissionGranted)
    #expect(!fixture.model.scanComplete)
    #expect(!fixture.model.concealed)
    #expect(!fixture.model.native.hasVisibleBoundary)
    #expect(fixture.model.items == originalItems)
    #expect(fixture.model.layout == originalLayout)
    #expect(fixture.model.reapplyNotBefore == nil)
  }

  @Test("A newer synchronous inventory supersedes an older background result")
  func synchronousAcceptanceWins() async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let old = fixture.begin(extra: "example.old")
    try await waitUntil { fixture.load.calls == 1 }
    fixture.model.accept(InventoryFixture.snapshot(extra: "example.current"))
    let currentLayout = fixture.model.layout
    let currentItems = fixture.model.items
    fixture.load.release()
    #expect(try await finish(old) == false)
    #expect(fixture.model.items == currentItems)
    #expect(fixture.model.layout == currentLayout)
    #expect(fixture.model.items.contains { $0.identity.persistentKey == "example.current" })
  }

  @Test("Only the newer asynchronous inventory can publish after a blocked query")
  func newerBackgroundAcceptanceWins() async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let old = fixture.begin(extra: "example.old")
    try await waitUntil { fixture.load.calls == 1 }
    let current = fixture.begin(extra: "example.current")
    try await waitUntil { current.outcome.started }
    fixture.load.release()
    #expect(try await finish(old) == false)
    try await waitUntil { fixture.load.calls == 2 }
    fixture.load.release()
    #expect(try await finish(current))
    #expect(fixture.model.items.contains { $0.identity.persistentKey == "example.current" })
    #expect(!fixture.model.items.contains { $0.identity.persistentKey == "example.old" })
    #expect(!fixture.model.layout.items.contains { $0.id == "example.old" })
  }

  @Test("Saved-layout history records the failed geometry check only on the deferred attempt")
  func recordsSavedLayoutRefusal() async throws {
    let fixture = try await InventoryFixture()
    defer { fixture.close() }
    let model = fixture.model
    _ = try await fixture.history.read()
    let url = try #require(fixture.history.url)
    let original = try Data(contentsOf: url)

    let geometry = DiagnosticHistory.ControlGeometryRefusal(check: .mirrorAmbiguous, control: .separator)
    model.runLayoutOperation(recovering: true) { markFailure in
      markFailure(.init(.fallbackNativeInventory))
      markFailure(.init(.compactControlGeometry, controlGeometry: geometry))
      throw NativeMenuActionError.inventoryUnavailable
    }
    try await waitUntil { !model.busy }
    let retry = try #require(model.reapplyNotBefore)
    #expect(retry > Date())
    model.runLayoutOperation(recovering: true) { _ in }
    try await waitUntil { !model.busy }

    _ = try await fixture.history.read()
    let events = try await DiagnosticHistory(url: url).read().filter { $0.operation == .savedLayout }
    try #require(events.count == 4)
    #expect(events.map(\.outcome) == [.started, .deferred, .started, .completed])
    #expect(events.map(\.reason) == [nil, .inventoryUnavailable, nil, nil])
    #expect(events.map(\.savedLayoutRefusal) == [nil, .compactControlGeometry, nil, nil])
    #expect(events.map(\.controlGeometryRefusal) == [nil, geometry, nil, nil])
    #expect(events[0].operationID == events[1].operationID)
    #expect(try Data(contentsOf: url).starts(with: original))
  }

  private func finish(_ pending: PendingAcceptance) async throws -> Bool {
    try await waitUntil { pending.outcome.result != nil }
    return try #require(pending.outcome.result as Bool?)
  }

  private func expectRevealCause(in fixture: InventoryFixture, equals cause: String?,
    inspectionRefusal: String? = nil) async throws {
    _ = try await fixture.history.read()
    let url = try #require(fixture.history.url)
    let reveals = try await DiagnosticHistory(url: url).read().filter { $0.category == .concealment }
    if let cause {
      let reveal = try #require(reveals.first)
      #expect(reveals.count == 1)
      #expect(reveal.reason == .inventoryUnavailable)
      let record = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reveal)) as? [String: Any])
      #expect(record["inventoryFailure"] as? String == cause)
      #expect(record["nativeInspectionRefusal"] as? String == inspectionRefusal)
    } else {
      #expect(reveals.isEmpty)
    }
  }
}

@MainActor
private final class InventoryFixture {
  final class Permission { var granted = true }
  let permission: Permission
  let load = DelayedInventoryMetadata()
  let model: AppModel
  let history: DiagnosticHistory
  private let historyDirectory: URL
  private let controls: StatusBarFixture

  init(acceptBaseline: Bool = true, metadataTimeout: Duration = WindowMetadataReader.defaultReadTimeout,
    sourceWindows: [WindowMetadata] = [],
    sourceStatusSnapshot: @escaping @Sendable () -> [StatusWindowState]? = { nil }) async throws {
    try StatusBarFixture.requireAppClosed()
    controls = StatusBarFixture(length: 24,
      metadataReader: WindowMetadataReader(timeout: metadataTimeout) { [load] ids in
        let sourceIDs = Set(sourceWindows.map(\.id))
        return load.read(ids.filter { !sourceIDs.contains($0) }) + sourceWindows.filter { ids.contains($0.id) }
      })
    controls.native.reveal(keepBoundaryVisible: true)
    let permission = Permission()
    self.permission = permission
    historyDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-\(UUID())")
    history = DiagnosticHistory(url: historyDirectory.appendingPathComponent("history.jsonl"))
    model = AppModel(native: controls.native, store: nil,
      loginItemStatus: LoginItemStatus(read: { .notRegistered }, register: {}, unregister: {}),
      currentAccessibilityPermission: { permission.granted }, diagnosticHistory: history,
      sourceStatusSnapshot: sourceStatusSnapshot)
    model.layout = SavedLayout(items: [SavedItem(id: "example.baseline", placement: .dropdown)])
    if acceptBaseline { model.accept(Self.snapshot()) }
    try await Task.sleep(for: .milliseconds(250))
  }

  func resizeLauncher() async throws {
    let width = try #require(controls.launcher.button?.bounds.width)
    controls.launcher.length = 48
    try await waitUntil { self.controls.launcher.button?.bounds.width != width }
  }

  func begin(extra: String, capturedAt: Date = Date()) -> PendingAcceptance {
    let outcome = AcceptanceOutcome()
    let snapshot = Self.snapshot(extra: extra, capturedAt: capturedAt)
    let task = Task { @MainActor [model] in
      outcome.started = true
      outcome.result = await model.acceptLatest(snapshot)
    }
    return PendingAcceptance(outcome: outcome, task: task)
  }

  static func snapshot(extra: String? = nil, capturedAt: Date = Date()) -> InventorySnapshot {
    let bundles = ["example.baseline"] + (extra.map { [$0] } ?? [])
    let items = IdentityAssessor().classify(bundles.enumerated().map { index, bundle in
      RawSourceItemObservation(runtimeID: "fixture:\(bundle)", processIdentifier: Int32(100 + index),
        bundleIdentifier: bundle, applicationName: bundle, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1200 + Double(index) * 28, y: 6, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index)
    })
    return InventorySnapshot(capturedAt: capturedAt, permission: .granted, completeness: .complete,
      items: items, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: items.count, sourceItemCount: items.count))
  }

  func close() {
    controls.close(stopping: model)
    load.release(4)
    let history = self.history
    let directory = historyDirectory
    Task {
      _ = try? await history.read()
      try? FileManager.default.removeItem(at: directory)
    }
  }
}

@MainActor
private final class AcceptanceOutcome {
  var started = false
  var result: Bool?
}

@MainActor
private struct PendingAcceptance {
  let outcome: AcceptanceOutcome
  let task: Task<Void, Never>
}

private final class SourceReadSequence: @unchecked Sendable {
  private let lock = NSLock()
  private let samples: [[StatusWindowState]]
  private var index = 0
  init(_ samples: [[StatusWindowState]]) { self.samples = samples }
  var count: Int { lock.withLock { index } }
  func next() -> [StatusWindowState]? {
    lock.withLock {
      defer { index += 1 }
      return samples.indices.contains(index) ? samples[index] : nil
    }
  }
}

private final class DelayedInventoryMetadata: @unchecked Sendable {
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private var callCount = 0
  private var completionCount = 0
  var calls: Int { lock.withLock { callCount } }
  var completed: Int { lock.withLock { completionCount } }

  func read(_ ids: [UInt32]) -> [WindowMetadata] {
    lock.withLock { callCount += 1 }
    guard gate.wait(timeout: .now() + 5) == .success else { return [] }
    let result = WindowMetadata.read(ids: ids)
    lock.withLock { completionCount += 1 }
    return result
  }

  func release(_ count: Int = 1) { for _ in 0..<count { gate.signal() } }
}
