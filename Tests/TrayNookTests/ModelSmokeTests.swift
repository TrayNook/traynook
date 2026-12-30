import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

/// Each case owns its status controls. No model borrows the running app's callbacks.
@Suite("Model smoke checks", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct ModelSmokeTests {
  private let controls: StatusBarFixture
  private var native: NativeMenuBarController { controls.native }
  private let hidden = SavedItem(id: "example.fixture", placement: .dropdown)
  private let displayChange = NSApplication.didChangeScreenParametersNotification.rawValue

  init() throws {
    try StatusBarFixture.requireAppClosed()
    controls = StatusBarFixture()
  }

  private func launchModel() -> AppModel {
    let model = AppModel(native: native, store: nil)
    model.permissionGranted = true
    model.scanComplete = true
    model.layout.items = [hidden]
    model.launchRestoreRunning = true
    return model
  }

  private func finish(_ model: AppModel) async throws {
    let task = try #require(model.operationTask)
    await task.value
    model.cancelScan()
    #expect(!model.busy)
  }

  private func snapshot(_ completeness: InventoryScanCompleteness = .complete,
    permission: AccessibilityPermissionStatus = .granted, items: [ClassifiedSourceItem] = [],
    windows: [StatusWindowState]? = nil) -> InventorySnapshot {
    InventorySnapshot(capturedAt: Date(), permission: permission, completeness: completeness,
      items: items, statusWindows: windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: items.count))
  }

  private func pair(_ first: UInt32, _ second: UInt32, onscreen: Bool? = nil) -> [ClassifiedSourceItem] {
    IdentityAssessor().classify([first, second].enumerated().map { index, window in
      RawSourceItemObservation(runtimeID: "10:\(index)", processIdentifier: 10,
        bundleIdentifier: "example.pair", applicationName: "Fixture", role: "AXMenuBarItem",
        frame: ItemFrame(x: 1100 + Double(index) * 24, y: 0, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
        isOnscreen: onscreen, statusWindowIdentifier: window)
    })
  }

  @Test("A display switch may replace ranked mirrors until unsafe placement is confirmed",
    arguments: ["display", "ordinary", "unsafe"])
  func rankedMirrors(_ scenario: String) {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    let original = pair(1, 2, onscreen: true)
    let mirrored = pair(11, 12, onscreen: true)
    let saved = SavedLayout(items: [SavedItem(id: "example.pair#w0", placement: .dropdown),
      SavedItem(id: "example.pair#w1")])
    model.layout = saved
    model.accept(snapshot(items: original))
    model.concealed = true
    if scenario != "ordinary" { model.environmentChanged(displayChange) }
    let unsafe = scenario == "unsafe"
    let prepared = AppModel.PreparedInventory(observed: mirrored, statusWindows: [],
      changes: AppModel.keyedChanges(from: original, to: mirrored), known: Set(saved.items.map(\.id)),
      hidden: saved.hiddenKeys)
    model.applyInventory(prepared, inspection: .init(setupMessage: nil, items: [
      "10:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
      "10:1": .init(behindBoundary: unsafe, isClipped: false, isVerifiedVisible: !unsafe),
    ]))
    if scenario == "display" {
      #expect(model.concealed && !model.canEdit && !model.canEditPlacement("example.pair#w0"))
      #expect(model.items == original && model.layout == saved)
      #expect(model.reapplyNotBefore == nil && model.lastReveal == nil)
      model.reveal()
      #expect(model.lastReveal?.reason == .userReveal)
    } else {
      #expect(!model.concealed && model.lastReveal?.reason == .identityReview)
    }
  }

  @Test("Temporary launch failures wait for a complete scan and retry once",
    arguments: [NativeMenuActionError.inventoryUnavailable, .inputNotIdle, .inputInterrupted, .placementInterrupted])
  func transientLaunch(_ error: NativeMenuActionError) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.showSettings = { Issue.record("A transient refusal opened Settings") }
    model.runLayoutOperation(recovering: false) { _ in
      if error == .inventoryUnavailable {
        model.accept(snapshot(.incomplete))
        try Task.checkCancellation()
      }
      throw error
    }
    try await finish(model)
    let retry = try #require(model.reapplyNotBefore)
    if error == .inventoryUnavailable {
      #expect(!model.scanComplete && !model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
      model.accept(snapshot())
    }
    #expect(!model.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true))
    #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    var retried = false
    model.runLayoutOperation(recovering: true) { _ in retried = true }
    try await finish(model)
    #expect(retried && model.reapplyNotBefore == nil)
  }

  @Test("Boundary overlap during preparation or final concealment keeps recovery", arguments: [false, true])
  func overlap(final: Bool) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.runLayoutOperation(recovering: true) { _ in
      let frame = ItemFrame(x: 1108, y: 6.5, width: 24, height: 24)
      let boundary = ItemFrame(x: 1129, y: 7.5, width: 2, height: 22)
      if final {
        let items = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "overlap",
          processIdentifier: 100, bundleIdentifier: hidden.id, applicationName: nil, role: "AXMenuBarItem",
          frame: frame, actions: ["AXPress"], metadata: .init(), observedOrder: 0)])
        try NativeMenuBarController.validateConcealment(items, allowedKeys: [hidden.id],
          boundary: boundary, safeFrame: ItemFrame(x: 956, y: -1, width: 772, height: 39))
      } else {
        _ = try NativeMenuBarController.checkedHiddenSide(frame, boundary: boundary)
      }
    }
    try await finish(model)
    let retry = try #require(model.reapplyNotBefore)
    #expect(!model.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true))
    #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
  }

  @Test("A superseded operation cannot retry after Show All",
    arguments: [NativeMenuActionError.inputNotIdle, .inputInterrupted, .inventoryUnavailable])
  func cancelLaunch(_ error: NativeMenuActionError) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.runLayoutOperation(recovering: false) { _ in model.reveal(); throw error }
    try await finish(model)
    #expect(model.reapplyNotBefore == nil && model.lastReveal?.reason == .userReveal)
  }

  @Test("Stopping a launch restore dismisses progress and ignores late native errors",
    arguments: ["cancelled", "timeout", "inventory"])
  func stopLaunchFeedback(_ outcome: String) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.showSettings = { Issue.record("A stopped restore opened Settings") }
    model.runLayoutOperation(recovering: true) { _ in
      model.performVisibilityAction(.stop)
      if outcome == "cancelled" { throw CancellationError() }
      if outcome == "timeout" { throw NativeMenuActionError.responseTimedOut }
      throw NativeMenuActionError.inventoryUnavailable
    }
    try await finish(model)
    #expect(model.message == nil)
    #expect(model.visibilityAction == .resume && !model.resumesOnOpen)
    #expect(model.lastReveal?.reason == .userReveal)
    model.dropdownOpened()
    #expect(!model.busy && !model.concealed && !model.awaitingLayoutRecovery)
  }

  @Test("Display cancellation retains the divider through verification", arguments: [false, true], [false, true])
  func displayCancellation(verified: Bool, cancelled: Bool) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.concealed = true
    var revealed = false
    let onReveal = native.onReveal
    native.onReveal = { revealed = true; onReveal?() }
    model.runOperation(deactivateApp: false) {
      model.environmentChanged(displayChange)
      if verified { model.validateConcealment { _ in true } }
      if cancelled { throw CancellationError() }
      throw NativeMenuActionError.inventoryUnavailable
    }
    try await finish(model)
    #expect(!revealed && model.lastReveal == nil && model.reapplyNotBefore == nil)
  }

  @Test("A display change preserves the handoff until a new action retires its watcher",
    arguments: ["replace", "reveal", "native", "external"])
  func handoff(_ action: String) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.runOperation(deactivateApp: false) {
      let preserved = native.verifyDisplayChangeBehavior {
        model.environmentChanged(displayChange)
        return model.operationTask?.isCancelled == false && model.watchPanel(dismissed: true)
      }
      #expect(preserved)
      let watcher = try #require(model.panelWatch)
      switch action {
      case "replace": model.watchPanel()
      case "reveal": model.reveal()
      case "native": native.reveal()
      default: native.onExternalReveal?()
      }
      #expect(watcher.isCancelled && model.panelWatch == nil)
    }
    try await finish(model)
  }

  @Test("Only an explicit reveal cancels recovery across display or active row changes",
    arguments: ["display", "before", "after", "row"])
  func interruptedLayout(_ event: String) async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    model.launchRestoreRunning = false
    model.runLayoutOperation(recovering: false) { _ in
      native.reveal()
      if event == "before" { model.reveal() }
      if event == "row" { native.onMenuBarRowChange?() } else { model.environmentChanged(displayChange) }
      if event == "after" { model.reveal() }
      try Task.checkCancellation()
    }
    try await finish(model)
    #expect(!model.concealed)
    if event == "before" || event == "after" {
      #expect(model.reapplyNotBefore == nil)
    } else {
      let retry = try #require(model.reapplyNotBefore)
      #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
      model.scanComplete = true
      #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    }
  }

  @Test("Permanent failures open Settings, preserving the original diagnostic")
  func permanentFailure() async throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    var original: DiagnosticsReport.Event?
    model.showSettings = { [weak model] in original = model?.lastReveal }
    model.runLayoutOperation(recovering: false) { _ in throw NativeMenuActionError.responseTimedOut }
    try await finish(model)
    #expect(model.reapplyNotBefore == nil && original?.reason == .operationFailure)
    #expect(model.lastReveal == original && original?.failure == "layout.responseTimedOut")
    model.runOperation(deactivateApp: false) {
      model.recordOperationFailure(AppError.message("Private item label"), context: "placement",
        affectedBundles: ["example.refusing"])
      original = model.lastReveal
      _ = model.acceptScanStatus(snapshot(.incomplete))
      throw AppError.message("Private item label")
    }
    try await finish(model)
    #expect(model.lastReveal == original && original?.failure == "placement.failed")
    #expect(!model.diagnosticsReport().text.contains("Private item label"))
  }

  @Test("An activation failure explains the next dropdown without opening Settings")
  func feedback() async throws {
    defer { controls.close() }
    let cases: [(Error?, String, String?)] = [
      (NativeMenuActionError.inventoryUnavailable, "activation", L("Couldn’t verify this icon. Click it to try again.")),
      (NativeMenuActionError.inputInterrupted, "activation", L("Couldn’t open the menu. Try again.")),
      (NativeMenuActionError.inputNotIdle, "activation", NativeMenuActionError.inputNotIdle.localizedDescription),
      (AppError.message("Activation"), "activation", "Activation"),
      (CancellationError(), "activation", nil), (nil, "activation", nil),
      (AppError.message("Background"), "selectedReturn", nil),
    ]
    for (error, context, expected) in cases {
      let model = AppModel(native: native, store: nil)
      model.permissionGranted = true
      model.showSettings = { Issue.record("Activation opened Settings") }
      model.runOperation(revealOnFailure: false, deactivateApp: false, diagnosticContext: context,
        activation: .init(.preparation)) {
        if let error { throw error }
      }
      try await finish(model)
      #expect(model.dropdownFailure == expected)
      model.message = nil
      model.dropdownOpened()
      if let expected { #expect(model.dropdownGuidance == expected) }
      model.dropdownClosed()
      #expect(model.dropdownFailure == nil)
    }
  }

  @Test("Save failures survive denied permission and permission changes preserve navigation")
  func permission() {
    defer { controls.close() }
    let failing = AppModel(native: native, store: LayoutStore(url: URL(fileURLWithPath: "/dev/null/layout.json")))
    failing.recoveryRequired = false
    failing.message = nil
    failing.layout.items = [hidden]
    failing.restoreAll()
    let message = L("Could not save layout. Check available disk space and folder permissions.")
    #expect(failing.recoveryRequired && failing.message == message)
    let denied = snapshot(.incomplete, permission: .denied)
    failing.accept(denied)
    #expect(failing.message == message)
    let model = AppModel(native: native, store: nil)
    for tab in [0, 2] {
      model.selectedTab = tab
      model.accept(denied)
      #expect(model.selectedTab == tab && model.diagnosticsReport().recoveryStatus == "launch")
    }
    model.dropdownOpened()
    #expect(model.dropdownShown && !model.busy && !model.canEdit)
    model.dropdownClosed()
    #expect(model.acceptScanStatus(snapshot()) && model.selectedTab == 2)
    model.reveal()
    #expect(model.diagnosticsReport().recoveryStatus != "launch")
  }

  @Test("Incomplete scans require native proof or one complete recovery")
  func incomplete() throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    let windows = [StatusWindowState(processIdentifier: 10, windowIdentifier: 1,
      frame: ItemFrame(x: -100, y: 0, width: 24, height: 24), isOnscreen: false)]
    model.accept(snapshot(windows: windows))
    model.concealed = true
    for _ in 0..<8 {
      #expect(!model.acceptScanStatus(snapshot(.incomplete, windows: windows)))
      #expect(model.concealed && !model.canEdit && model.reapplyNotBefore == nil)
    }
    for _ in 0..<3 {
      #expect(!model.acceptScanStatus(snapshot(.incomplete)))
      #expect(model.concealed && model.reapplyNotBefore == nil)
    }
    #expect(!model.acceptScanStatus(snapshot(.incomplete)) && !model.concealed)
    let retry = try #require(model.reapplyNotBefore)
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    #expect(!model.acceptScanStatus(snapshot(.incomplete)) && model.reapplyNotBefore == retry)
    #expect(model.acceptScanStatus(snapshot()))
    #expect(!model.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true))
    #expect(model.takeLayoutRecovery(now: retry, inputIsIdle: true))
    #expect(!model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    model.environmentChanged("fixture")
    model.reveal()
    #expect(model.reapplyNotBefore == nil)
    model.environmentChanged("fixture")
    native.onExternalReveal?()
    #expect(model.reapplyNotBefore == nil)
  }

  @Test("A replaced sibling requires review while returning singletons keep recovery",
    arguments: ["sibling", "known", "new"])
  func arrivals(_ scenario: String) {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    let sibling = scenario == "sibling"
    func source(_ name: String, _ pid: Int32, _ x: Double) -> RawSourceItemObservation {
      .init(runtimeID: "\(pid):0", processIdentifier: pid, bundleIdentifier: name, applicationName: nil,
        role: "AXMenuBarItem", frame: .init(x: x, y: 0, width: 24, height: 24), actions: ["AXPress"],
        metadata: .init(), observedOrder: Int(pid), isOnscreen: false, statusWindowIdentifier: UInt32(pid))
    }
    let first = source(hidden.id, 10, -100), bar = source("example.bar", 20, 900)
    if sibling {
      model.layout.items = [SavedItem(id: "example.pair#w0", placement: .dropdown),
        SavedItem(id: "example.pair#w1", placement: .alwaysHidden)]
    } else if scenario == "known" { model.layout.items.append(SavedItem(id: "example.bar")) }
    model.accept(snapshot(items: sibling ? pair(1, 2) : IdentityAssessor().classify([first])))
    model.environmentChanged("fixture")
    model.accept(snapshot(items: sibling ? pair(3, 2) : IdentityAssessor().classify([first, bar])))
    if sibling {
      #expect(model.reapplyNotBefore == nil && model.lastReveal?.reason == .identityReview)
    } else {
      #expect(model.layout.items.contains(SavedItem(id: "example.bar")))
      #expect(model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true))
    }
  }

  @Test("Stop and Keep All Visible allow saved edits and Undo without restarting concealment",
    arguments: [VisibilityAction.stop, .keepVisible], ["picker", "preview", "undo", "display"])
  func editWhileVisible(_ action: VisibilityAction, _ path: String) throws {
    let model = launchModel()
    defer { controls.close(stopping: model) }
    let key = "example.edit"
    model.layout.items.append(SavedItem(id: key))
    let original = model.layout
    let undo = model.undoManager
    undo.groupsByEvent = false
    model.performVisibilityAction(action)
    if path == "display" {
      model.layout.items = [SavedItem(id: key)]
      model.environmentChanged(displayChange)
      model.scanComplete = true
    }
    func arrive() {
      model.items = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "edit",
        processIdentifier: 101, bundleIdentifier: key, applicationName: key, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1100, y: 0, width: 24, height: 24), actions: ["AXPress"],
        metadata: .init(), observedOrder: 0)])
    }
    // Undo can encounter a live owner even when the edit was made offline.
    if path != "undo" { arrive() }
    undo.beginUndoGrouping()
    if path == "preview" {
      #expect(model.commitPreviewMove(key, to: .dropdown))
    } else {
      model.setPlacement(key, .dropdown)
    }
    undo.endUndoGrouping()
    let edited = model.layout
    #expect(edited.items.contains(SavedItem(id: key, placement: .dropdown)))
    try #require(!model.busy && model.pendingPlacementKeys.isEmpty)
    if path == "undo" { arrive() }
    undo.undo()
    if path != "display" { #expect(model.layout == original) }
    try #require(!model.busy)
    undo.redo()
    #expect(model.layout == edited)
    model.dropdownOpened()
    #expect(!model.busy && !model.concealed && !model.resumesOnOpen)
    #expect(model.visibilityAction == .resume)
    model.dropdownClosed()
    model.performVisibilityAction(.resume)
    #expect(model.busy)
    model.performVisibilityAction(.stop) // Cancel before any native work.
  }

  @Test("Preview edits reject unsafe drops, support Undo and batch independent moves")
  func editing() {
    let editing = launchModel()
    defer { controls.close(stopping: editing) }
    let keys = ["example.first", "example.second", "example.third", "com.apple.fixture"]
    editing.items = IdentityAssessor().classify(keys.enumerated().map { index, key in
      RawSourceItemObservation(runtimeID: "\(index):0", processIdentifier: Int32(index + 10),
        bundleIdentifier: key, applicationName: key, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1100 + Double(index) * 24, y: 0, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index)
    })
    let original = SavedLayout(items: [
      SavedItem(id: keys[0], placement: .dropdown), SavedItem(id: "example.missing", placement: .dropdown),
      SavedItem(id: keys[1], placement: .dropdown), SavedItem(id: keys[2], placement: .dropdown),
      SavedItem(id: keys[3]),
    ])
    editing.layout = original
    var dropdownClosed = false
    editing.closeDropdown = { dropdownClosed = true }
    editing.setPlacement(keys[0], .dropdown)
    #expect(editing.layout == original && !editing.busy && !editing.undoManager.canUndo && !dropdownClosed)
    #expect(!editing.commitPreviewMove(keys[3], to: .dropdown))
    #expect(!editing.commitPreviewMove("example.unknown", to: .dropdown))
    #expect(!editing.commitPreviewMove(keys[0], to: .dropdown, before: "example.missing"))
    #expect(editing.layout == original && !editing.undoManager.canUndo)
    #expect(editing.commitPreviewMove(keys[2], to: .dropdown))
    #expect(!editing.undoManager.canUndo && !editing.busy)

    let undo = editing.undoManager
    undo.groupsByEvent = false
    undo.beginUndoGrouping()
    #expect(editing.commitPreviewMove(keys[2], to: .dropdown, before: keys[0]))
    undo.endUndoGrouping()
    let moved = original.moving(keys[2], to: .dropdown, before: keys[0])
    #expect(editing.layout == moved && undo.canUndo && !editing.busy)
    undo.undo()
    #expect(editing.layout == original && !undo.canUndo && undo.canRedo)
    undo.redo()
    #expect(editing.layout == moved && undo.canUndo && !undo.canRedo)
    editing.busy = true
    #expect(!editing.commitPreviewMove(keys[0], to: .dropdown, before: keys[2]) && editing.layout == moved)
    editing.busy = false
    undo.beginUndoGrouping()
    defer { undo.endUndoGrouping() }
    editing.setPlacement(keys[0], .menuBar)
    #expect(editing.busy && dropdownClosed && editing.message == nil && !editing.canEdit)
    #expect(!editing.canEditPlacement(keys[0]) && editing.canEditPlacement(keys[1]))
    #expect(editing.pendingPlacementKeys == [keys[0]])
    dropdownClosed = false
    editing.setPlacement(keys[1], .alwaysHidden)
    #expect(editing.pendingPlacementKeys == [keys[0], keys[1]] && !dropdownClosed)
    #expect(!editing.canEditPlacement(keys[1]) && editing.canEditPlacement(keys[2]))
    #expect(editing.layout.items.contains(SavedItem(id: keys[0])))
    #expect(editing.layout.items.contains(SavedItem(id: keys[1], placement: .alwaysHidden)))
    let queued = editing.layout
    editing.setPlacement(keys[0], .dropdown)
    #expect(editing.layout == queued && editing.pendingPlacementKeys == [keys[0], keys[1]])
    editing.reveal()
    editing.setPlacement(keys[2], .menuBar)
    #expect(!editing.canEditPlacement(keys[2]) && editing.layout == queued)
  }
}
