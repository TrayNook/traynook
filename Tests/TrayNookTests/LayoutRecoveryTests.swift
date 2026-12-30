import Foundation
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Deferred layout work")
@MainActor
struct LayoutRecoveryTests {
  @Test("Only a repeated, verified launcher obstruction holds a due layout retry")
  func clippedLauncherRetry() {
    let start = Date()
    let attempt = UUID()
    let active = LayoutRecovery.applying(attempt, automatic: true)
    func finish(_ state: LayoutRecovery, visible: Bool? = false,
      stage: DiagnosticHistory.SavedLayoutRefusal = .compactControlGeometry,
      control: DiagnosticHistory.ControlGeometryRefusal.Control = .launcher,
      check: DiagnosticHistory.ControlGeometryRefusal.Check = .homeOffscreen) -> LayoutRecovery {
      var geometry = DiagnosticHistory.ControlGeometryRefusal(check: check, control: control)
      geometry.launcherVisibleWithoutSeparator = visible
      return state.finishing(attempt, error: NativeMenuActionError.inventoryUnavailable,
        refusal: .init(stage, controlGeometry: geometry), concealed: false,
        hasHidden: true, permission: true, storageFailed: false, now: start)
    }

    let retry = finish(active)
    #expect(retry.pending && retry.watchesIdentities)
    #expect(retry.reservation(at: start.addingTimeInterval(2), launcherObstructed: false) == nil)
    for tick in 1...100 {
      let now = start.addingTimeInterval(Double(tick * 3))
      #expect(retry.reservation(at: now, launcherObstructed: true) == nil)
      #expect(retry.reservation(at: now, launcherObstructed: false) == .reserved(nil))
    }
    for other in [finish(active, visible: true), finish(active, visible: nil),
      finish(active, stage: .finalConcealment), finish(active, control: .separator),
      finish(active, check: .mirrorUnavailable)] {
      #expect(other.reservation(at: .distantFuture, launcherObstructed: true) == .reserved(nil))
    }
    for newer in [LayoutRecovery.paused, .temporary, .review(.identityReview), .applying(UUID(), automatic: false)] {
      #expect(finish(newer) == newer)
      #expect(newer.reservation(at: .distantFuture, launcherObstructed: false) == nil)
    }
    let asleep = retry.interrupted(concealed: false, hasHidden: true, suspending: true)
    #expect(asleep == .suspended)
    let awake = asleep.interrupted(concealed: false, hasHidden: true, suspending: false)
    #expect(awake.reservation(at: .distantFuture, launcherObstructed: true) == .reserved(nil))
  }

  @Test("An interrupted apply always settles, and a late outcome cannot replace newer intent")
  func layoutAttemptOutcomes() {
    let now = Date()
    let id = UUID()
    for automatic in [false, true] {
      let active = LayoutRecovery.applying(id, automatic: automatic)
      for error: Error in [CancellationError(), NativeMenuActionError.inputNotIdle,
        NativeMenuActionError.inputInterrupted, NativeMenuActionError.placementInterrupted,
        NativeMenuActionError.inventoryUnavailable] {
        let retry = active.finishing(id, error: error, concealed: false,
          hasHidden: true, permission: true, storageFailed: false, now: now)
        #expect(retry.deadline == now.addingTimeInterval((error as? NativeMenuActionError) == .inventoryUnavailable ? 3 : 0.4))
        for later in [LayoutRecovery.paused, .temporary, .review(.identityReview), .suspended,
          .checking, .applying(UUID(), automatic: automatic), retry] {
          for outcome in [nil, error] {
            #expect(later.finishing(id, error: outcome, concealed: false,
              hasHidden: true, permission: true, storageFailed: false) == later)
          }
        }
        #expect(active.finishing(id, error: error, concealed: true,
          hasHidden: true, permission: true, storageFailed: false) == .checking)
        #expect(active.finishing(id, error: error, concealed: false,
          hasHidden: true, permission: false, storageFailed: false, now: now) == .waiting(now, .permissionDenied))
        #expect(active.finishing(id, error: error, concealed: false,
          hasHidden: true, permission: true, storageFailed: true) == .review(.operationFailure))
        #expect(active.finishing(id, error: error, concealed: false,
          hasHidden: false, permission: true, storageFailed: false) == .idle)
      }
      #expect(active.finishing(id, error: NativeMenuActionError.responseTimedOut, concealed: false,
        hasHidden: true, permission: true, storageFailed: false) == .review(.responseTimedOut))
      #expect(active.finishing(id, error: nil, concealed: true,
        hasHidden: true, permission: true, storageFailed: false) == .checking)
      #expect(active.finishing(id, error: nil, concealed: false,
        hasHidden: true, permission: true, storageFailed: false) == .review(.operationFailure))
    }
  }

  @Test("A cleared obstacle needs two fresh polls and can return before input settles",
    arguments: ["absent", "bound", "system", "sibling", "otherOwner", "duplicate", "visible", "missing"])
  func passiveObstacle(_ scenario: String) throws {
    let now = Date()
    let owner = scenario == "system" ? "com.apple.example" : "example.block"
    let hidden: Set<String> = [owner]
    let frame = ItemFrame(x: 970, y: 6, width: 22, height: 24)
    let block = StatusWindowState(processIdentifier: 41200, windowIdentifier: 52, frame: frame, isOnscreen: true)
    let peer = StatusWindowState(processIdentifier: 42200, windowIdentifier: 53,
      frame: ItemFrame(x: 1310, y: 6, width: 22, height: 24), isOnscreen: true)
    func source(_ w: StatusWindowState, fallback: Bool) -> RawSourceItemObservation {
      RawSourceItemObservation(runtimeID: "test-\(w.windowIdentifier)", processIdentifier: w.processIdentifier,
        bundleIdentifier: owner, applicationName: nil, role: fallback ? "UnverifiedStatusWindow" : "AXMenuBarItem",
        frame: w.frame, actions: fallback ? [] : ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0,
        isOnscreen: true, statusWindowIdentifier: w.windowIdentifier)
    }
    let id = UUID()
    var state = LayoutRecovery.applying(id, automatic: true)
    do {
      try NativeMenuBarController.validateConcealment(IdentityAssessor().classify([source(block, fallback: true)]),
        allowedKeys: hidden, boundary: ItemFrame(x: 1000, y: 7, width: 2, height: 22),
        safeFrame: ItemFrame(x: 700, y: 0, width: 900, height: 40), statusWindows: [peer, block])
      Issue.record("An unverified obstacle must block expansion")
    } catch {
      state = state.finishing(id, error: error, concealed: false, hasHidden: true, permission: true, storageFailed: false)
    }
    guard case .obstructed = state else { Issue.record("Missing passive check"); return }
    let initial = state
    func poll(_ change: String, _ offset: Double) -> InventorySnapshot {
      var windows = [peer]
      var sources: [RawSourceItemObservation] = []
      if change != "absent" {
        windows.append(block)
        sources.append(source(block, fallback: change == "visible"))
      }
      if change == "duplicate" { windows.append(block) }
      if change == "otherOwner" {
        windows[1] = StatusWindowState(processIdentifier: 999, windowIdentifier: 52, frame: frame, isOnscreen: true)
      }
      if change == "sibling" {
        let other = StatusWindowState(processIdentifier: block.processIdentifier, windowIdentifier: 54,
          frame: peer.frame, isOnscreen: true)
        windows.append(other)
        sources.append(source(other, fallback: false))
      }
      return InventorySnapshot(capturedAt: now.addingTimeInterval(offset), permission: .granted,
        items: IdentityAssessor().classify(sources), statusWindows: change == "missing" ? nil : windows, warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: sources.count))
    }
    for interruption in [nil, poll("visible", -0.5), poll("absent", -6), poll("absent", -1)] {
      state = initial.observing(poll("absent", -1), on: 1, hidden: hidden, now: now)
      #expect(state.deadline == nil)
      #expect(state.interrupted(concealed: false, hasHidden: true, suspending: true) == initial)
      state = state.observing(interruption, on: 1, hidden: hidden, now: now)
      #expect(state == initial)
    }
    state = state.observing(poll(scenario, -0.5), on: 1, hidden: hidden, now: now)
    #expect(state.deadline == nil)
    state = state.observing(poll(scenario, -0.1), on: 1, hidden: hidden, now: now)
    #expect((state.deadline == now) == ["absent", "bound"].contains(scenario))
    #expect(state.observing(poll("visible", 0), on: 1, hidden: hidden, now: now) == initial)
  }

  @Test("A passive retry needs two polls from the same active row even while input stays busy",
    arguments: ["switched", "mixed", "unknown", "confirmedThenSwitched"])
  func passiveObstacleRow(_ variation: String) throws {
    let now = Date()
    let screens: [(id: UInt32, bounds: CGRect)] = [
      (1, CGRect(x: 0, y: 0, width: 1600, height: 1000)), (2, CGRect(x: 1600, y: 0, width: 1600, height: 1000))
    ]
    func source(_ x: Double, _ id: UInt32, _ pid: Int32, _ name: String) -> RawSourceItemObservation {
      RawSourceItemObservation(runtimeID: "test-\(id)", processIdentifier: pid, bundleIdentifier: name,
        applicationName: nil, role: "AXMenuBarItem", frame: ItemFrame(x: x, y: 6, width: 22, height: 24),
        actions: ["AXPress"], metadata: .init(), observedOrder: 0, isOnscreen: true, statusWindowIdentifier: id)
    }
    func window(_ item: RawSourceItemObservation) -> StatusWindowState {
      StatusWindowState(processIdentifier: item.processIdentifier, windowIdentifier: item.statusWindowIdentifier!,
        frame: item.frame!, isOnscreen: true)
    }
    let blocker = source(970, 50, 500, "com.apple.controlcenter")
    let items = IdentityAssessor().classify([blocker])
    let obstacle = try #require(ConcealmentObstacle(items[0], windows: [window(blocker)], items: items,
      boundary: ItemFrame(x: 1000, y: 7, width: 2, height: 22),
      safeFrame: ItemFrame(x: 700, y: 0, width: 900, height: 36)))
    let left = [source(900, 51, 501, "test.hide"), source(1300, 52, 502, "test.keep")]
    let right = [source(2500, 53, 501, "test.hide"), source(2900, 54, 502, "test.keep")]
    let windows = (left + right).map(window)
    var state = LayoutRecovery.obstructed([obstacle], candidate: nil)
    func poll(_ ax: [RawSourceItemObservation], _ step: Int) {
      let snapshot = InventorySnapshot(capturedAt: now.addingTimeInterval(Double(step - 5) / 10),
        permission: .granted, items: IdentityAssessor().classify(ax), statusWindows: windows, warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: ax.count))
      let display = NativeMenuBarController.inventoryDisplay(for: ax, screens: screens, windows: windows)
      state = state.observing(snapshot, on: display, hidden: ["test.hide"], now: now)
    }
    poll(left, 1)
    if variation == "confirmedThenSwitched" {
      poll(left, 2)
      #expect(state.deadline == now)
    }
    switch variation {
    case "mixed": poll([left[0], right[1]], 3)
    case "unknown": poll([], 3)
    default: poll(right, 3)
    }
    #expect(state.deadline == nil)
    poll(right, 4)
    #expect((state.deadline == now) == ["switched", "confirmedThenSwitched"].contains(variation))
    poll(right, 5)
    #expect(state.deadline == now)
  }

  @Test("An interrupted passive retry still watches the obstacle before the next placement",
    arguments: ["switched", "unknown", "returned", "reused", "repeated", "moved"])
  func interruptedObstacleRetry(_ variation: String) throws {
    let now = Date()
    let hidden: Set<String> = ["example.hide"]
    let frame = ItemFrame(x: 970, y: 6, width: 22, height: 24)
    let block = StatusWindowState(processIdentifier: 41200, windowIdentifier: 52, frame: frame, isOnscreen: true)
    let source = RawSourceItemObservation(runtimeID: "block", processIdentifier: block.processIdentifier,
      bundleIdentifier: "com.apple.controlcenter", applicationName: nil, role: "AXMenuBarItem", frame: frame,
      actions: [], metadata: .init(), observedOrder: 0, isOnscreen: true, statusWindowIdentifier: 52)
    let items = IdentityAssessor().classify([source])
    let obstacle = try #require(ConcealmentObstacle(items[0], windows: [block], items: items,
      boundary: ItemFrame(x: 1000, y: 6, width: 2, height: 22),
      safeFrame: ItemFrame(x: 700, y: 0, width: 900, height: 36)))
    func poll(_ step: Int, _ change: String = "") -> InventorySnapshot {
      let peer = StatusWindowState(processIdentifier: 41201, windowIdentifier: 53,
        frame: ItemFrame(x: change == "moved" ? 1280 : 1320, y: 6, width: 22, height: 24), isOnscreen: true)
      var windows = [peer]
      if change == "returned" { windows.append(block) }
      if change == "reused" {
        windows.append(StatusWindowState(processIdentifier: 999, windowIdentifier: 52, frame: frame, isOnscreen: true))
      }
      return InventorySnapshot(capturedAt: now.addingTimeInterval(Double(step - 5) / 10),
        permission: .granted, items: change == "returned" ? items : [], statusWindows: windows, warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: 1))
    }
    let initial = LayoutRecovery.obstructed([obstacle], candidate: nil)
    let first = initial.observing(poll(1), on: 1, hidden: hidden, now: now)
    #expect(first.reservation(at: now) == nil)
    let ready = first.observing(poll(2), on: 1, hidden: hidden, now: now)
    let reserved = try #require(ready.reservation(at: now))
    #expect(reserved.reservation(at: now) == nil)
    let retry = try #require(reserved.obstacleRetry)
    let id = UUID()
    let active = LayoutRecovery.applying(id, automatic: true, retry: retry)
    let row: UInt32? = variation == "unknown" ? nil : (variation == "switched" ? 3 : 1)
    let sample = poll(variation == "repeated" ? 2 : 3, variation)
    #expect(retry.accepts(sample, on: row, hidden: hidden, now: now) == (variation == "moved"))
    let prepared = AppModel.PreparedInventory(observed: sample.items, statusWindows: sample.statusWindows,
      changes: [], known: hidden, hidden: hidden, observedDisplay: row)
    #expect(prepared.canPublish(sample, for: retry, now: now) == (variation == "moved"))
    #expect(prepared.canPublish(sample, for: nil, now: now))
    for state in [reserved, active] {
      for sleep in [true, false] {
        #expect(state.interrupted(concealed: false, hasHidden: true, suspending: sleep) == initial)
      }
    }
    for error: Error in [CancellationError(), NativeMenuActionError.inputInterrupted,
      NativeMenuActionError.inventoryUnavailable] {
      let next = active.finishing(id, error: error, concealed: false, hasHidden: true,
        permission: true, storageFailed: false)
      #expect(next == initial)
      #expect(next.observing(poll(4, "returned"), on: 3, hidden: hidden, now: now) == initial)
      let clear = next.observing(poll(4), on: 3, hidden: hidden, now: now)
      #expect(clear.deadline == nil)
      #expect(clear.observing(poll(5), on: 3, hidden: hidden, now: now).deadline == now)
    }
    #expect(active.finishing(id, error: nil, concealed: true, hasHidden: true,
      permission: true, storageFailed: false) == .checking)
    #expect(active.finishing(id, error: NativeMenuActionError.responseTimedOut, concealed: false,
      hasHidden: true, permission: true, storageFailed: false) == .review(.responseTimedOut))
  }

  @Test("Clearing a temporary system obstacle needs stable peers and distinct polls",
    arguments: ["stable", "onePoint", "twoPoints", "newWindow", "movedPeer", "placeholder",
      "missingRow", "hiddenMoves", "width", "samePoll", "cumulative", "blockedAgain"])
  func systemObstacleClears(_ variation: String) throws {
    let now = Date()
    let owner = "com.apple.controlcenter"
    let hidden: Set<String> = ["example.hidden"]
    let row = ItemFrame(x: 0, y: 0, width: 1600, height: 36)
    let boundary = ItemFrame(x: 1000, y: 7, width: 2, height: 22)
    func snapshot(_ step: Int) -> InventorySnapshot {
      var windows = [StatusWindowState]()
      var observations = [RawSourceItemObservation]()
      func add(_ bundle: String, _ pid: Int32, _ id: UInt32, _ x: Double, width: Double = 22,
        measured: Bool = true, verified: Bool = true) {
        let frame = ItemFrame(x: x, y: 0, width: width, height: 36)
        windows.append(StatusWindowState(processIdentifier: pid, windowIdentifier: id, frame: frame,
          isOnscreen: true, menuBarRow: measured ? row : nil))
        observations.append(RawSourceItemObservation(runtimeID: "test-\(id)", processIdentifier: pid,
          bundleIdentifier: bundle, applicationName: nil, role: verified ? "AXMenuBarItem" : "UnverifiedStatusWindow",
          frame: frame, actions: verified ? ["AXPress"] : [], metadata: LiveAccessibilityMetadata(),
          observedOrder: observations.count, isOnscreen: true, statusWindowIdentifier: id))
      }
      if step == 0 || (step == 3 && variation == "blockedAgain") { add(owner, 500, 51, 960) }
      add(owner, 500, step > 0 && variation == "newWindow" ? 56 : 52,
        step > 0 && variation == "movedPeer" ? 930 : 1400,
        measured: step == 0 || variation != "missingRow", verified: step == 0 || variation != "placeholder")
      add("example.hidden", 600, 53, step == 2 && variation == "hiddenMoves" ? 901 : 900)
      let dx: Double = switch variation {
      case "onePoint": step == 2 ? 1 : 0
      case "twoPoints": step == 2 ? 2 : 0
      case "cumulative": Double(step)
      default: 0
      }
      add("example.bar", 700, 54, 1300 + dx, width: step == 2 && variation == "width" ? 23 : 22)
      return InventorySnapshot(capturedAt: now.addingTimeInterval(Double(step - 4) / 10),
        permission: .granted, items: IdentityAssessor().classify(observations),
        statusWindowRuntimeIDs: Set(windows.map(\.windowIdentifier)), statusWindows: windows, warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 3, sourceItemCount: observations.count))
    }
    let id = UUID()
    var state = LayoutRecovery.applying(id, automatic: true)
    let initial = snapshot(0)
    do {
      try NativeMenuBarController.validateConcealment(initial.items, allowedKeys: hidden,
        boundary: boundary, safeFrame: row, statusWindows: initial.statusWindows)
      Issue.record("The original obstacle is still present")
    } catch {
      state = state.finishing(id, error: error, concealed: false, hasHidden: true, permission: true, storageFailed: false)
    }
    guard case .obstructed = state else { Issue.record("Missing passive recovery"); return }
    state = state.observing(snapshot(1), on: 1, hidden: hidden, now: now)
    #expect(state.deadline == nil)
    state = state.observing(snapshot(2), on: 1, hidden: hidden, now: now)
    let cleared = ["stable", "onePoint", "cumulative", "samePoll", "blockedAgain"].contains(variation)
    #expect((state.deadline == now) == cleared)
    if cleared {
      let last = snapshot(variation == "samePoll" ? 2 : 3)
      state = state.observing(last, on: 1, hidden: hidden, now: now)
      #expect((state.deadline == now) == ["stable", "onePoint"].contains(variation))
    }
  }

  @Test("A protected copy cannot replace its original Accessibility binding during recovery",
    arguments: ["stable", "renamed", "unidentified", "missingRow", "movedCopy", "newCopy",
      "extra", "alone", "reused", "returned", "singleChanged", "singleLost", "separateAX"])
  func protectedPeerCopies(_ variation: String) throws {
    let now = Date()
    let owner = "com.apple.controlcenter"
    let hidden: Set<String> = ["example.hidden"]
    let row = ItemFrame(x: 0, y: 0, width: 1600, height: 36)
    let other = ItemFrame(x: 1600, y: 0, width: 1400, height: 32)
    func snapshot(_ step: Int, changed: Bool = false) -> InventorySnapshot {
      var windows = [StatusWindowState]()
      var sources = [RawSourceItemObservation]()
      func add(_ id: UInt32, _ inset: Double, on display: ItemFrame, named name: String? = nil,
        pid: Int32 = 500, measured: Bool = true) {
        let frame = ItemFrame(x: display.maxX - inset, y: display.y, width: 22, height: display.height)
        windows.append(StatusWindowState(processIdentifier: pid, windowIdentifier: id, frame: frame,
          isOnscreen: true, menuBarRow: measured ? display : nil))
        guard display == row || (step == 0 && variation == "separateAX" && id == 151) else { return }
        sources.append(RawSourceItemObservation(runtimeID: "test-\(id)", processIdentifier: pid,
          bundleIdentifier: owner, applicationName: nil, role: "AXMenuBarItem", frame: frame, actions: [],
          metadata: .init(identifierCandidate: name), observedOrder: sources.count,
          isOnscreen: true, statusWindowIdentifier: id))
      }
      let single = variation.hasPrefix("single")
      if step == 0 || (changed && variation == "returned") {
        add(50, 640, on: row, named: "temporary")
        if !single { add(150, 640, on: other) }
      }
      if !changed || variation != "alone" {
        let renamed = changed && ["renamed", "singleChanged"].contains(variation)
        let missing = variation == "unidentified" || (changed && variation == "singleLost")
        add(51, 200, on: row, named: missing ? nil : (renamed ? "microphone" : "network"))
      }
      if !single {
        add(changed && variation == "newCopy" ? 152 : 151, changed && variation == "movedCopy" ? 202 : 200,
          on: other, named: "independent", pid: changed && variation == "reused" ? 501 : 500,
          measured: !changed || variation != "missingRow")
        if changed && variation == "extra" { add(153, 100, on: other) }
        if variation == "stable" {
          let third = ItemFrame(x: -1600, y: 0, width: 1600, height: 36)
          if step == 0 { add(250, 640, on: third) }
          add(251, 200, on: third)
        }
      }
      return InventorySnapshot(capturedAt: now.addingTimeInterval(Double(step - 5) / 10),
        permission: .granted, items: IdentityAssessor().classify(sources), statusWindows: windows, warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 1, sourceItemCount: sources.count))
    }
    let first = snapshot(0)
    let windows = try #require(first.statusWindows)
    let boundary = ItemFrame(x: 1000, y: 7, width: 2, height: 22)
    let obstacle = try #require(ConcealmentObstacle(first.items[0], windows: windows,
      items: first.items, boundary: boundary, safeFrame: row))
    #expect(obstacle == ConcealmentObstacle(first.items[0], windows: windows.reversed(),
      items: first.items, boundary: boundary, safeFrame: row))
    let start = LayoutRecovery.obstructed([obstacle], candidate: nil)
    let once = start.observing(snapshot(1), on: 1, hidden: hidden, now: now)
    #expect(once.deadline == nil)
    let changed = once.observing(snapshot(2, changed: true), on: 1, hidden: hidden, now: now)
    if variation != "stable" { #expect(changed == start) }
    let ready = once.observing(snapshot(2), on: 1, hidden: hidden, now: now)
    if ["unidentified", "separateAX"].contains(variation) {
      #expect(ready == start)
      return
    }
    let retry = try #require(ready.reservation(at: now)?.obstacleRetry)
    #expect(retry.accepts(snapshot(3, changed: true), on: 1, hidden: hidden, now: now) == (variation == "stable"))
  }

  @Test("An expanded divider alone cannot verify hidden windows",
    arguments: ["settled", "visible", "mirror", "wrongSide", "changedOwner", "noBaseline", "missing"])
  func verifyAfterExpansion(_ scenario: String) throws {
    let frame = ItemFrame(x: -1000, y: 1, width: 24, height: 24)
    let observation = RawSourceItemObservation(runtimeID: "fixture", processIdentifier: 100,
      bundleIdentifier: "example.hidden", applicationName: nil, role: "AXMenuBarItem", frame: frame,
      actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: false,
      statusWindowIdentifier: 100)
    let items = IdentityAssessor().classify([observation])
    var before = [StatusWindowState(processIdentifier: 100, windowIdentifier: 100, frame: frame, isOnscreen: false)]
    var after = [StatusWindowState(processIdentifier: scenario == "changedOwner" ? 101 : 100,
      windowIdentifier: 100, frame: frame, isOnscreen: scenario == "visible")]
    if scenario == "mirror" {
      let mirror = StatusWindowState(processIdentifier: 100, windowIdentifier: 101, frame: frame, isOnscreen: true)
      before.append(mirror)
      after.append(mirror)
    }
    let inspection = NativeMenuBarController.Inspection(setupMessage: nil,
      items: ["fixture": .init(behindBoundary: scenario != "wrongSide", isClipped: true, isVerifiedVisible: false)])
    #expect(AppModel.verifiedHiddenWindows(hidden: ["example.hidden"], items: items,
      before: scenario == "noBaseline" ? nil : before, after: scenario == "missing" ? nil : after,
      inspection: inspection) == (scenario == "settled"))
  }

  @Test("An unrelated promotion delays the divider refresh until the next eligible observation")
  func delayedMirrorRefresh() {
    let first = MirrorRefresh.Binding(id: 1, pid: 100, bundle: "first")
    let second = MirrorRefresh.Binding(id: 2, pid: 200, bundle: "second")
    var state = MirrorRefresh()
    var writes = 0
    var blocked = true
    func refresh() -> Bool {
      guard !blocked else { return false }
      writes += 1
      return true
    }
    for _ in 0..<3 { state.update(visible: [first], refresh: refresh) }
    #expect(writes == 0)
    blocked = false
    for _ in 0..<4 { state.update(visible: [first], refresh: refresh) }
    #expect(writes == 1)

    // A second copy can disappear during the wait. The original owner
    // already received its adjustment and must not trigger another one.
    blocked = true
    state.update(visible: [first, second], refresh: refresh)
    blocked = false
    state.update(visible: [first], refresh: refresh)
    #expect(writes == 1)
    state.update(visible: [], refresh: refresh)
    state.update(visible: [first, second], refresh: refresh)
    #expect(writes == 2)
    // An explicit Retry while blocked also survives until the next scan.
    blocked = true
    state.invalidate("first")
    state.update(visible: [first, second], refresh: refresh)
    #expect(writes == 2)
    blocked = false
    state.update(visible: [first, second], refresh: refresh)
    state.update(visible: [first, second], refresh: refresh)
    #expect(writes == 3)
  }

  @Test("A stable new mirror of the same app gets one adjustment even without an empty poll")
  func replacedMirrorRefresh() {
    typealias Binding = MirrorRefresh.Binding
    let original = Binding(id: 1, pid: 100, bundle: "owner")
    let replaced = Binding(id: 2, pid: 100, bundle: "owner")
    let relaunched = Binding(id: 2, pid: 200, bundle: "owner")
    let third = Binding(id: 3, pid: 200, bundle: "owner")
    var state = MirrorRefresh()
    var writes = 0
    func poll(_ copies: Set<Binding>, blocked: Bool = false) {
      state.update(visible: copies) {
        guard !blocked else { return false }
        writes += 1
        return true
      }
    }

    poll([original])
    for id in 10...30 { poll([Binding(id: UInt32(id), pid: 100, bundle: "owner")]) }
    poll([original])
    #expect(writes == 1)
    poll([replaced])
    poll([replaced], blocked: true)
    #expect(writes == 1)
    for _ in 0..<4 { poll([replaced]) }
    #expect(writes == 2)
    for _ in 0..<4 { poll([relaunched]) }
    #expect(writes == 3)
    poll([relaunched, third])
    poll([relaunched])
    #expect(writes == 3)
    for _ in 0..<4 { poll([relaunched, third]) }
    #expect(writes == 4)
    poll([relaunched])
    poll([relaunched, third])
    #expect(writes == 4)
    poll([relaunched, third])
    #expect(writes == 5)
    state.invalidate("owner")
    poll([relaunched, third])
    #expect(writes == 6)
  }

  private func fixture(window: UInt32? = 11) -> ClassifiedSourceItem {
    IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "100:fixture", processIdentifier: 100,
      bundleIdentifier: "example.fixture", applicationName: "Fixture", role: "AXMenuBarItem",
      frame: ItemFrame(x: 1250, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: true,
      statusWindowIdentifier: window)])[0]
  }

  @Test("Interruptions yield immediately and exhaust a per-item budget, even in a batch")
  func boundedBacklog() throws {
    let source = fixture()
    var queue = PlacementBacklog()
    for previous in 0..<3 {
      queue.deferMove("first", source: source, to: .dropdown, priorInterruptions: previous)
      queue.deferMove("next", source: source, to: .menuBar, priorInterruptions: 0)
      #expect(queue.isWaiting == (previous < 2))
      #expect(queue.requests["first"]?.interruptions == previous + 1)
    }
    #expect(queue.paused)
    queue.togglePause()
    #expect(queue.isWaiting && queue.requests["first"]?.interruptions == 0)
    queue.togglePause()
    #expect(!queue.isWaiting)
    queue.hold("next", source: source, to: .alwaysHidden)
    #expect(queue.paused && queue.requests["next"]?.destination == .alwaysHidden)
    queue.remove("first")
    #expect(queue.paused)
    queue.remove("next")
    #expect(!queue.paused && !queue.isWaiting)
  }

  @Test("An old placement cannot be replayed after Undo, owner exit or a window replacement")
  func revalidatesPendingMove() throws {
    var queue = PlacementBacklog()
    queue.deferMove("item", source: fixture(), to: .dropdown, priorInterruptions: 0)
    let request = try #require(queue.requests["item"])
    #expect(request.matches(fixture(), destination: .dropdown))
    #expect(!request.matches(fixture(), destination: .menuBar))
    #expect(!request.matches(fixture(window: 12), destination: .dropdown))
    #expect(!request.matches(nil, destination: .dropdown))
  }

  @Test("Missing or null window IDs cannot confirm the source of a deferred drag",
    arguments: [UInt32?.none, 0])
  func unverifiedDeferredSource(window: UInt32?) throws {
    var queue = PlacementBacklog()
    queue.deferMove("example.fixture", source: fixture(window: window), to: .dropdown, priorInterruptions: 0)
    let request = try #require(queue.requests["example.fixture"])
    #expect(!request.matches(fixture(window: window), destination: .dropdown))
  }

  @Test("Only a current Control Center visibility transition gets a second targeted read")
  func controlCenterRecheck() async {
    let control = "com.apple.controlcenter"
    for (owner, current, expected) in [(control, true, 2), (control, false, 1), ("example.app", true, 1)] {
      var reads = 0
      let failure = DiagnosticHistory.NativeInspectionFailure(visibilityChange: .becameOffscreen,
        bundleIdentifier: owner)
      let result = await InventoryService.inspect(isCurrent: { current }, read: {
        reads += 1
        return reads == 1 ? .failure(failure) : .success(.init(setupMessage: nil, items: [:]))
      })
      #expect(reads == expected)
      if expected == 2 { #expect((try? result.get()) != nil) }
      else { #expect(result == .failure(failure)) }
    }
  }

  @Test("A second refusal remains unsafe and cannot start another retry")
  func persistentMismatch() async {
    var reads = 0
    let failure = DiagnosticHistory.NativeInspectionFailure(visibilityChange: .becameOffscreen,
      bundleIdentifier: "com.apple.controlcenter")
    let result = await InventoryService.inspect(isCurrent: { true }, read: {
      reads += 1
      return .failure(failure)
    })
    #expect(reads == 2 && result == .failure(failure))
  }

  @Test("Display bursts coalesce and cancelled recovery cannot refresh")
  func debounce() async throws {
    let scheduler = RecoveryScheduler()
    var refreshes = [Int]()
    for index in 0..<56 {
      scheduler.schedule(after: .milliseconds(5), ready: { true }, refresh: { refreshes.append(index) })
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while refreshes.isEmpty, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(refreshes == [55])
    scheduler.schedule(after: .zero, ready: { false }, refresh: { refreshes.append(56) })
    await Task.yield()
    scheduler.cancel()
    try await Task.sleep(for: .milliseconds(20))
    #expect(refreshes == [55])
  }

  @Test("A stuck discovery releases its caller and ignores the late result")
  func discoveryTimeout() async throws {
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let reader = LatestRead<Int, Int>(label: "test.discovery", timeout: .seconds(2)) { input in
      if input == 0 { gate.wait() }
      return input
    }
    let result = await reader.read(0, until: .now.advanced(by: .milliseconds(50)))
    #expect(result == nil)
    gate.signal()
    #expect(await reader.read(1) == 1)
    reader.shutdown()
  }
}
