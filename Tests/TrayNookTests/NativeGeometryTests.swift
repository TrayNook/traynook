import AppKit
@testable import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Native menu-bar geometry")
@MainActor
struct NativeGeometryTests {
  private let safeFrame = ItemFrame(x: 900, y: 0, width: 540, height: 24)
  private let boundary = ItemFrame(x: 1222, y: 0, width: 18, height: 24)
  private let launcher = ItemFrame(x: 1240, y: 0, width: 24, height: 24)

  @Test("Repositioning and final concealment can replace an owner lookup gap on the same row",
    arguments: ["settled", "mixed", "truncated", "budget", "missing", "stale", "expired",
      "cancelled", "input", "denied", "sameRead", "again", "replaced", "shifted", "visible"],
    [DiagnosticHistory.SavedLayoutRefusal.finalConcealment, .repositionedNativeInventory])
  func finalConcealmentOwnerGap(_ scenario: String, stage: DiagnosticHistory.SavedLayoutRefusal) async throws {
    let start = Date().addingTimeInterval(-0.2)
    func sample(second: Bool) -> InventorySnapshot {
      let failed = !second || scenario == "again"
      let windows = [StatusWindowState(processIdentifier: 101, windowIdentifier: 10,
        frame: boundary, isOnscreen: true),
        StatusWindowState(processIdentifier: second && scenario == "replaced" ? 202 : 102,
          windowIdentifier: 11, frame: second && scenario == "shifted" ? boundary : launcher,
          isOnscreen: second && scenario == "visible")]
      let failures = failed ? windows.map { window in
        AccessibilityScanFailure(processIdentifier: window.processIdentifier,
          operation: scenario == "mixed" && window.windowIdentifier == 11 ? .message : .ownerUnavailable,
          elapsedMilliseconds: 0, budgetExceeded: false)
      } : []
      let captured = second && scenario != "sameRead" ? Date() : start
      return InventorySnapshot(capturedAt: scenario == "stale" ? .distantPast : captured,
        permission: second && scenario == "denied" ? .denied : .granted,
        completeness: failed ? .incomplete : .complete, items: [],
        statusWindows: scenario == "missing" ? nil : windows, warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 30, inspectedApplicationCount: 2, sourceItemCount: 0,
          incompleteApplicationCount: scenario == "truncated" ? 3 : failures.count,
          firstFailures: failures, budgetExceeded: scenario == "budget"))
    }
    let first = sample(second: false)
    let next = sample(second: true)
    var reads = 0, waits = 0
    let task = Task { @MainActor in
      try await NativeMenuBarController.recheckLayoutInventory(in: first, at: .layout(stage),
        until: scenario == "expired" ? .now : .now + .seconds(3), pause: {
          waits += 1
          if scenario == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
        }, read: {
          if scenario == "input" { throw NativeMenuActionError.inputNotIdle }
          reads += 1
          return next
        })
    }
    do {
      let result = try await task.value
      #expect(scenario == "settled" && result == next)
    } catch is CancellationError {
      #expect(scenario == "cancelled")
    } catch NativeMenuActionError.inputNotIdle {
      #expect(scenario == "input")
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(!["settled", "cancelled", "input"].contains(scenario))
    }
    let eligible = !["mixed", "truncated", "budget", "missing", "stale", "expired"].contains(scenario)
    #expect(waits == (eligible ? 1 : 0))
    #expect(reads == (eligible && scenario != "cancelled" && scenario != "input" ? 1 : 0))
  }

  @Test("Separator preparation can replace a single AX timeout on an unchanged, verified row",
    arguments: ["settled", "stale", "future", "unavailable", "owner", "unaccounted", "budget", "error",
      "again", "changed", "bundle", "placeholder", "cancelled", "input", "denied", "revoked", "late", "placement", "final",
      "fallback"], [DiagnosticHistory.SavedLayoutRefusal.initialNativeInventory, .repositionedNativeInventory])
  func initialLayoutTimeout(_ scenario: String, preparation: DiagnosticHistory.SavedLayoutRefusal) async throws {
    let first = TimeoutInventory.snapshot(["stale", "future", "unavailable", "owner", "unaccounted", "budget",
      "error", "bundle", "denied"].contains(scenario) ? scenario : "missing")
    let source = TimeoutInventory.snapshot(scenario == "placeholder" ? "" : "actionable")
    let stage: DiagnosticHistory.SavedLayoutRefusal = switch scenario {
    case "placement": .operationInventory
    case "final": .finalConcealment
    case "fallback": .fallbackNativeInventory
    default: preparation
    }
    var reads = 0
    let task = Task { @MainActor in
      try await NativeMenuBarController.recheckLayoutInventory(in: first, at: .layout(stage),
        until: scenario == "late" ? .now : .now + .seconds(3),
        pause: { if scenario == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } } },
        read: {
          reads += 1
          if scenario == "input" { throw NativeMenuActionError.inputNotIdle }
          if scenario == "again" { return TimeoutInventory.snapshot("missing") }
          return InventorySnapshot(capturedAt: Date(), permission: scenario == "revoked" ? .denied : .granted,
            items: source.items, statusWindowRuntimeIDs: source.statusWindowRuntimeIDs,
            statusWindows: scenario == "changed" ? TimeoutInventory.snapshot("geometry").statusWindows : source.statusWindows,
            warnings: [], metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: 2))
        })
    }
    do {
      let accepted = try await task.value
      #expect(scenario == "settled" && accepted.items == source.items)
    } catch is CancellationError {
      #expect(scenario == "cancelled")
    } catch NativeMenuActionError.inputNotIdle {
      #expect(scenario == "input")
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(!["settled", "input", "cancelled"].contains(scenario))
    }
    let replaced = ["settled", "again", "changed", "bundle", "placeholder", "input", "revoked"].contains(scenario)
    #expect(reads == (replaced ? 1 : 0))
  }

  @Test("A movement scan can replace one unrelated AX timeout only on an unchanged, unambiguous row",
    arguments: ["settled", "target", "sibling", "stale", "error", "budget", "bundle", "changed",
      "again", "placeholder", "input", "cancelled", "expired", "denied", "duplicate", "actions"])
  func movementTimeout(_ scenario: String) async throws {
    let first = TimeoutInventory.snapshot(["sibling", "stale", "error", "budget", "bundle", "duplicate",
      "actions"].contains(scenario) ? scenario : "missing")
    let replacement = TimeoutInventory.snapshot(scenario == "placeholder" ? "" : "actionable")
    var reads = 0, waits = 0
    let task = Task { @MainActor in
      try await NativeMenuBarController.recheckLayoutInventory(in: first,
        at: .movement(excluding: scenario == "target" ? [100, 102] : [100]),
        until: scenario == "expired" ? .now : .now + .milliseconds(500),
        pause: {
          waits += 1
          if scenario == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
        }, read: {
          reads += 1
          if scenario == "input" { throw NativeMenuActionError.inputNotIdle }
          if scenario == "again" { return TimeoutInventory.snapshot("missing") }
          return InventorySnapshot(capturedAt: Date(), permission: scenario == "denied" ? .denied : .granted,
            items: replacement.items, statusWindowRuntimeIDs: replacement.statusWindowRuntimeIDs,
            statusWindows: scenario == "changed" ? TimeoutInventory.snapshot("geometry").statusWindows : first.statusWindows,
            warnings: [], metrics: ScanMetrics(durationMilliseconds: 10, inspectedApplicationCount: 2, sourceItemCount: 2))
        })
    }
    do {
      let result = try await task.value
      #expect(scenario == "settled" && result.items == replacement.items)
    } catch is CancellationError {
      #expect(scenario == "cancelled")
    } catch NativeMenuActionError.inputNotIdle {
      #expect(scenario == "input")
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(!["settled", "input", "cancelled"].contains(scenario))
    }
    let eligible = ["settled", "again", "bundle", "changed", "placeholder", "input", "denied", "cancelled"].contains(scenario)
    #expect(waits == (eligible ? 1 : 0))
    #expect(reads == (eligible && scenario != "cancelled" ? 1 : 0))
  }

  @Test("An intervening native window can veto a return edge without becoming a target",
    arguments: ["clear", "packed", "touching", "detached", "otherRow", "tallPanel", "before", "after", "unknownOwner"])
  func promotionReturnEdge(_ variant: String) throws {
    typealias Controller = NativeMenuBarController
    let source = ItemFrame(x: -800, y: 0, width: 34, height: 37)
    let right = ItemFrame(x: -692, y: 0, width: 34, height: 37)
    let x: Double = switch variant {
    case "touching": -766
    case "detached": -730
    case "before": -836
    case "after": -656
    default: -764
    }
    let frame = ItemFrame(x: x, y: variant == "otherRow" ? -1117 : 0,
      width: 34, height: variant == "tallPanel" ? 280 : 37)
    let peer = Controller.StatusWindowBinding(id: 550, pid: 41000,
      bundle: variant == "unknownOwner" ? nil : "test.owner")
    let windows: [Controller.StatusWindow] = variant == "clear" ? [] : [(peer, frame, false)]
    let adjacent = ["packed", "touching", "unknownOwner"].contains(variant)
    let occupied = adjacent || variant == "detached"
    #expect(Controller.windowsInGap(from: source, to: right, windows: windows).isEmpty == !occupied)
    let obstacles = try Controller.returnObstacles(source: source, right: right, windows: windows, hasLeft: true)
    #expect(obstacles.count == (occupied ? 1 : 0))
    if adjacent {
      #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        try Controller.returnObstacles(source: source, right: right, windows: windows, hasLeft: false)
      }
    } else {
      #expect(try Controller.returnObstacles(source: source, right: right, windows: windows, hasLeft: false).isEmpty)
    }
  }

  @Test("Uniform native spacing can identify a blocked edge even beyond the landing tolerance",
    arguments: [0.0, 2, 3, 6, 10])
  func spacedReturnGap(_ spacing: Double) throws {
    typealias Controller = NativeMenuBarController
    func frame(_ index: Int) -> ItemFrame {
      ItemFrame(x: -900 + Double(index) * (34 + spacing), y: 0, width: 34, height: 37)
    }
    let peer = Controller.StatusWindowBinding(id: 550, pid: 41000, bundle: "test.owner")
    let windows: [Controller.StatusWindow] = [(peer, frame(1), false)]
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try Controller.returnObstacles(source: frame(0), right: frame(2), windows: windows, hasLeft: false)
    }
    #expect(try Controller.returnObstacles(source: frame(0), right: frame(2), windows: windows, hasLeft: true).count == 1)
  }

  @Test("An occupied return edge needs the verified neighbor on the original side",
    arguments: ["before", "after", "divider", "gone", "unmeasured", "reappeared", "otherRow", "two", "crossedOne"])
  func reservedReturnEdge(_ variant: String) {
    typealias Controller = NativeMenuBarController
    let left = ItemFrame(x: -800, y: 0, width: 34, height: 37)
    let first = Controller.StatusWindowBinding(id: 550, pid: 41000, bundle: "test.owner")
    let second = Controller.StatusWindowBinding(id: 650, pid: 41200, bundle: nil)
    let pair = ["two", "crossedOne"].contains(variant)
    let remaining: Set<UInt32> = ["gone", "reappeared"].contains(variant) ? [] : pair ? [550, 650] : [550]
    var windows: [Controller.StatusWindow] = []
    if !["gone", "unmeasured"].contains(variant) {
      windows.append((first, ItemFrame(x: variant == "after" ? -836 : -764,
        y: variant == "otherRow" ? -1117 : 0, width: 34, height: 37), false))
    }
    if pair {
      windows.append((second, ItemFrame(x: variant == "two" ? -728 : -836, y: 0, width: 34, height: 37), false))
    }
    let allowed = Controller.returnEdgeIsClear(destination: left, afterLeft: !["divider", "gone"].contains(variant),
      reserved: [550, 650], remaining: remaining, originalRow: [first, second], windows: windows)
    #expect(allowed == ["before", "gone", "two"].contains(variant))
  }

  @Test("A replacement in an occupied return gap cannot be crossed when its window number changes",
    arguments: ["right", "divider", "left", "afterLeft", "afterRight", "known", "reused", "otherRow",
      "panel", "partial", "none", "clear"])
  func replacementReturnEdge(_ variant: String) {
    typealias Controller = NativeMenuBarController
    let edge = ItemFrame(x: -700, y: 0, width: variant == "divider" ? 1730 : 34, height: 37)
    let known = Controller.StatusWindowBinding(id: 640, pid: 41200, bundle: "test.opaque")
    let replacement = Controller.StatusWindowBinding(
      id: ["known", "reused"].contains(variant) ? known.id : 651,
      pid: variant == "reused" ? 41201 : known.pid, bundle: known.bundle)
    let frame = ItemFrame(x: ["afterLeft", "afterRight"].contains(variant) ? -658 : -743,
      y: variant == "otherRow" ? -1117 : 0, width: 34, height: variant == "panel" ? 220 : 37)
    let afterLeft = ["left", "afterLeft", "partial"].contains(variant)
    var windows: [Controller.StatusWindow] = variant == "none" ? [] : [(replacement, frame, false)]
    let remaining: Set<UInt32> = variant == "partial" ? [660] : []
    if variant == "partial" {
      windows.append((.init(id: 660, pid: 41300, bundle: nil),
        ItemFrame(x: -655, y: 0, width: 34, height: 37), false))
    }
    let clear = Controller.returnEdgeIsClear(destination: edge, afterLeft: afterLeft,
      reserved: variant == "clear" ? [] : [650, 660], remaining: remaining, originalRow: [known], windows: windows)
    #expect(clear == !["right", "divider", "left", "reused", "partial"].contains(variant))
  }

  @Test("A reserved left edge stays first when the spacer exits or changes ID",
    arguments: ["original", "gone", "visible", "reused", "rightBlocked"])
  func reservedReturnNeighbor(_ variant: String) throws {
    typealias Controller = NativeMenuBarController
    let source = Controller.StatusWindowBinding(id: 10, pid: 41000, bundle: "test.owner")
    let left = Controller.StatusWindowBinding(id: 11, pid: 41001, bundle: "test.left")
    let right = Controller.StatusWindowBinding(id: 12, pid: 41002, bundle: "test.right")
    var current = [source, right]
    if variant == "reused" {
      current.append(.init(id: left.id, pid: 41101, bundle: left.bundle))
    } else if variant != "gone" {
      current.append(left)
    }
    let anchor = try Controller.restorationAnchor(source: source, preferred: right, boundary: nil,
      current: current, preferredIsHidden: variant != "rightBlocked", preferAlternate: true,
      alternate: left, alternateIsInSection: { _ in variant != "visible" })
    #expect(anchor == (["original", "rightBlocked"].contains(variant) ? left : right))
  }

  @Test("A login separator request accounts for the observed gap to protected items")
  func separatorPositionClosesLoginGap() {
    // At login, the last of the old three attempts left the separator at
    // x=1168 with a protected item to its left at x=1120.
    #expect(NativeMenuBarController.nextBoundaryPosition(from: 673, shortfall: 1168 - 1120,
      clippedAt: nil) == 729)
    #expect(NativeMenuBarController.nextBoundaryPosition(from: 729, shortfall: 4,
      clippedAt: nil) == 753)
  }

  @Test("A clipped separator request searches back toward the last visible slot")
  func separatorPositionBacksOffFromClipping() {
    #expect(NativeMenuBarController.nextBoundaryPosition(from: 673, shortfall: 48,
      clippedAt: 729) == 701)
    #expect(NativeMenuBarController.nextBoundaryPosition(from: 728, shortfall: 4,
      clippedAt: 729) == nil)
  }

  @Test("Automatic separator recovery keeps the saved launcher slot when its window is clipped")
  func separatorRecoveryPreservesLauncher() {
    #expect(!NativeMenuBarController.shouldResetLauncher(isVisible: false,
      savedPosition: 527, displayWidths: [1728, 2560]))
    #expect(!NativeMenuBarController.shouldResetLauncher(isVisible: false,
      savedPosition: 1900, displayWidths: [1728, 2560]))
    #expect(!NativeMenuBarController.shouldResetLauncher(isVisible: false,
      savedPosition: 527, displayWidths: []))
  }

  @Test("Only a unique TrayNook window can authorize a launcher reset")
  func launcherResetRequiresExactWindow() {
    let frame = CGRect(x: 1320, y: 0, width: 38, height: 37)
    let clipped = WindowMetadata(id: 10, pid: 100, frame: frame, isVisible: false)
    let visible = WindowMetadata(id: 10, pid: 100, frame: frame, isVisible: true)
    let foreign = WindowMetadata(id: 10, pid: 200, frame: frame, isVisible: false)
    let other = WindowMetadata(id: 11, pid: 100, frame: frame, isVisible: false)
    func visibility(_ windows: [WindowMetadata]) -> Bool? {
      NativeMenuBarController.launcherVisibility(id: 10, ownPID: 100, metadata: windows)
    }
    for windows in [[], [foreign], [other], [clipped, visible], [clipped, foreign]] {
      let observed = visibility(windows)
      #expect(observed == nil)
      #expect(!NativeMenuBarController.shouldResetLauncher(isVisible: observed,
        savedPosition: 6000, displayWidths: [1728]))
    }
    #expect(visibility([clipped]) == false)
    #expect(visibility([visible]) == true)
  }

  @Test("Automatic recovery can rescue a launcher with an out-of-range slot and confirmed clipping")
  func separatorRecoveryRescuesUnusableLauncher() {
    for visibility: Bool? in [nil, true] {
      #expect(!NativeMenuBarController.shouldResetLauncher(isVisible: visibility,
        savedPosition: 6000, displayWidths: [1728, 2560]))
    }
    #expect(NativeMenuBarController.shouldResetLauncher(isVisible: false,
      savedPosition: 6000, displayWidths: [1728, 2560]))
  }

  @Test("An offscreen launcher delays retries only on its own active row with no slot repair due")
  func launcherObstruction() {
    let first = CGRect(x: 0, y: 0, width: 1728, height: 37)
    let second = CGRect(x: 0, y: -1080, width: 1920, height: 24)
    let frame = CGRect(x: 1320, y: 0, width: 38, height: 37)
    let home = WindowMetadata(id: 10, pid: 100, frame: frame, isVisible: false)
    let mirror = WindowMetadata(id: 11, pid: 100, frame: frame.offsetBy(dx: 0, dy: -1080), isVisible: true)
    let other = WindowMetadata(id: 10, pid: 200, frame: frame, isVisible: false)
    func blocked(_ metadata: [WindowMetadata], active: UInt32? = 1, position: Double = 372,
      rows: [(UInt32, CGRect)]? = nil) -> Bool {
      NativeMenuBarController.launcherObstructed(id: 10, ownPID: 100, metadata: metadata,
        activeDisplay: active, menuBarRows: rows ?? [(1, first), (2, second)], savedPosition: position)
    }
    #expect(blocked([home, mirror], position: 1900))
    #expect(!blocked([home, mirror], position: 1921))
    #expect(!blocked([home, mirror], active: 2))
    #expect(!blocked([home], active: nil))
    #expect(blocked([home], active: nil, rows: [(UInt32(1), first)]))
    #expect(!blocked([home], rows: [(UInt32(1), first), (UInt32(2), first)]))
    #expect(!blocked([.init(id: 10, pid: 100, frame: frame, isVisible: true)]))
    for sample in [[], [mirror], [other], [home, other], [home, home]] {
      #expect(!blocked(sample))
    }
  }

  @Test("Refused separator placement restores its previous preferred slot after cleanup",
    arguments: [600, nil] as [Int?])
  func preparedSeparatorRollsBackRefusal(previous: Int?) async throws {
    let domain = "TrayNookTests.separator.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let boundary = "NSStatusItem Preferred Position TrayNook.HiddenBoundary"
    let launcher = "NSStatusItem Preferred Position TrayNookLauncher"
    defaults.set(previous, forKey: boundary)
    defaults.set(341, forKey: launcher)
    let position = NativeMenuBarController.BoundaryPositionRollback(in: defaults)
    var cleaned = false
    await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try await position.prepare(cleanup: { _ in
        cleaned = true
        #expect(defaults.object(forKey: boundary) as? Int == 0)
      }) { preservePosition in
        preservePosition()
        defaults.set(0, forKey: boundary)
        throw NativeMenuActionError.inventoryUnavailable
      }
    }
    #expect(cleaned)
    #expect(defaults.object(forKey: boundary) as? Int == previous)
    #expect(defaults.integer(forKey: launcher) == 341)
  }

  @Test("Cancelled separator placement restores probes and keeps successful requests")
  func preparedSeparatorKeepsSuccessfulRequest() async throws {
    let domain = "TrayNookTests.separator.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let boundary = "NSStatusItem Preferred Position TrayNook.HiddenBoundary"
    let position = NativeMenuBarController.BoundaryPositionRollback(in: defaults)
    defaults.set(600, forKey: boundary)
    await #expect(throws: CancellationError.self) {
      try await position.prepare(cleanup: { _ in }) { preservePosition in
        preservePosition()
        defaults.set(0, forKey: boundary)
        throw CancellationError()
      }
    }
    #expect(defaults.integer(forKey: boundary) == 600)
    try await position.prepare(cleanup: { _ in
      Issue.record("Successful preparation should leave its native slot in place")
    }) { preservePosition in
      preservePosition()
      defaults.set(515, forKey: boundary)
    }
    #expect(defaults.integer(forKey: boundary) == 515)
  }

  @Test("Synchronous separator removal consumes its active rollback before delayed cancellation")
  func preparedSeparatorRestoresOnRemoval() async throws {
    let domain = "TrayNookTests.separator.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let boundary = "NSStatusItem Preferred Position TrayNook.HiddenBoundary"
    let position = NativeMenuBarController.BoundaryPositionRollback(in: defaults)
    defaults.set(600, forKey: boundary)
    position.restore()
    #expect(defaults.integer(forKey: boundary) == 600)
    await #expect(throws: CancellationError.self) {
      try await position.prepare(cleanup: { _ in }) { preservePosition in
        preservePosition()
        defaults.set(0, forKey: boundary)
        position.restore()
        #expect(defaults.integer(forKey: boundary) == 600)
        defaults.set(515, forKey: boundary)
        throw CancellationError()
      }
    }
    #expect(defaults.integer(forKey: boundary) == 515)
  }

  @Test("Display attachment grows concealment and removal never shrinks it")
  func concealmentLengthRetainsDisplayCoverage() {
    let initial = NativeMenuBarController.concealmentLength(current: 2, displayWidths: [1728])
    #expect(initial == 1730)
    let connected = NativeMenuBarController.concealmentLength(current: initial, displayWidths: [1728, 3008])
    #expect(connected == 3010)
    #expect(NativeMenuBarController.concealmentLength(current: connected, displayWidths: [1728]) == connected)
    #expect(NativeMenuBarController.concealmentLength(current: connected, displayWidths: []) == connected)
    #expect(NativeMenuBarController.concealmentLength(current: connected,
      displayWidths: [.nan, .infinity, -1, 0]) == connected)
  }

  @Test("Only unambiguous onscreen AX source rows identify the inventory display")
  func inventoryDisplayRejectsSyntheticAndMixedRows() {
    let screens: [(id: UInt32, bounds: CGRect)] = [
      (1, CGRect(x: 0, y: 0, width: 1728, height: 1117)),
      (2, CGRect(x: -700, y: -1692, width: 3008, height: 1692)),
    ]
    func source(y: Double, role: String = "AXMenuBarItem", onscreen: Bool? = true) -> RawSourceItemObservation {
      RawSourceItemObservation(runtimeID: "fixture:\(y)", processIdentifier: 100,
        bundleIdentifier: "example.fixture", applicationName: "Fixture", role: role,
        frame: ItemFrame(x: 1200, y: y, width: 24, height: 24), actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: onscreen)
    }
    var screenReads = 0
    func readScreens() -> [(id: UInt32, bounds: CGRect)] { screenReads += 1; return screens }
    let hidden = NativeMenuBarController.inventoryDisplay(for: [source(y: 6.5, onscreen: false)], screens: readScreens())
    #expect(hidden == nil && screenReads == 0)
    let visible = NativeMenuBarController.inventoryDisplay(for: [source(y: 6.5), source(y: 8)], screens: readScreens())
    #expect(visible == 1 && screenReads == 1)
    #expect(NativeMenuBarController.inventoryDisplay(for: [source(y: 6.5)], screens: screens) == 1)
    #expect(NativeMenuBarController.inventoryDisplay(for: [source(y: -1692)], screens: screens) == 2)
    #expect(NativeMenuBarController.inventoryDisplay(for: [source(y: 6.5), source(y: -1692)], screens: screens) == nil)
    #expect(NativeMenuBarController.inventoryDisplay(for: [source(y: 6.5),
      source(y: -1692, role: "UnverifiedStatusWindow")], screens: screens) == 1)
    for observations in [[], [source(y: 6.5, onscreen: false)], [source(y: 6.5, onscreen: nil)],
      [source(y: 6.5, role: "UnverifiedStatusWindow")], [source(y: 2000)]] {
      #expect(NativeMenuBarController.inventoryDisplay(for: observations, screens: screens) == nil)
    }
  }

  @Test("Physical camera clipping uses display coordinates without a boundary window")
  func cameraCutoutCoordinates() {
    let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let left = CGRect(x: 0, y: 1085, width: 772, height: 32)
    let right = CGRect(x: 956, y: 1085, width: 772, height: 32)
    #expect(NativeMenuBarController.cameraOcclusion(left: left, right: right,
      screenFrame: screen, displayBounds: screen) == ItemFrame(x: 772, y: 0, width: 184, height: 32))
    #expect(NativeMenuBarController.cameraOcclusion(left: nil, right: nil,
      screenFrame: screen, displayBounds: screen) == nil)
    #expect(NativeMenuBarController.cameraOcclusion(left: left, right: left,
      screenFrame: screen, displayBounds: screen) == nil)
    #expect(NativeMenuBarController.cameraOcclusion(
      left: CGRect(x: -1920, y: 1956, width: 800, height: 24),
      right: CGRect(x: -960, y: 1956, width: 960, height: 24),
      screenFrame: CGRect(x: -1920, y: 900, width: 1920, height: 1080),
      displayBounds: CGRect(x: -1920, y: -1080, width: 1920, height: 1080))
      == ItemFrame(x: -1120, y: -1080, width: 160, height: 24))
  }

  @Test("Polling another row preserves concealment when its launcher exceeds the default bar height")
  func liveRowSafety() throws {
    // Captured at the false reveal: the global bar thickness was 22, but
    // the mirrored launcher filled a 24-point WindowServer status window.
    let horizontal = ItemFrame(x: -495, y: -1440, width: 2560, height: 22)
    let window = CGRect(x: 1862, y: -1440, width: 38, height: 24)
    let safe = NativeMenuBarController.menuBarSafeFrame(horizontalArea: horizontal, controlWindow: window)
    let launcher = ItemFrame(x: 1869.75, y: -1440, width: 22.5, height: 24)
    for boundary in [ItemFrame(x: 1475, y: -1439, width: 2, height: 22),
      ItemFrame(x: -1085, y: -1439, width: 2562, height: 22)] {
      #expect(NativeMenuBarController.launcherIsSafe(launcher, boundary: boundary,
        safeFrame: safe, expanded: boundary.width > 2))
    }
    #expect(safe.contains(ItemFrame(x: 1525, y: -1440, width: 26, height: 24)))

    // A notched display also has taller native windows than its auxiliary
    // area. Its horizontal cutout exclusion must remain intact.
    let notched = NativeMenuBarController.menuBarSafeFrame(
      horizontalArea: ItemFrame(x: 956, y: 0, width: 772, height: 32),
      controlWindow: CGRect(x: 1527, y: 0, width: 38, height: 37))
    #expect(notched.contains(ItemFrame(x: 1535, y: 2.5, width: 22, height: 32)))
    #expect(!notched.contains(ItemFrame(x: 940, y: 2.5, width: 22, height: 32)))
    #expect(!notched.contains(ItemFrame(x: 1535, y: 40, width: 22, height: 24)))
  }

  @Test("Live Quartz status-window frames keep the content's right edge fixed while expanding")
  func liveControlButtonFrames() throws {
    let compact = try #require(NativeMenuBarController.controlButtonFrame(
      in: CGRect(x: 1132, y: 0, width: 18, height: 37), width: 2, height: 22))
    let expanded = try #require(NativeMenuBarController.controlButtonFrame(
      in: CGRect(x: -1428, y: 0, width: 2578, height: 37), width: 2562, height: 22))
    #expect(compact == CGRect(x: 1140, y: 7.5, width: 2, height: 22))
    #expect(expanded == CGRect(x: -1420, y: 7.5, width: 2562, height: 22))
    #expect(expanded.maxX == compact.maxX)

    let launcher = try #require(NativeMenuBarController.controlButtonFrame(
      in: CGRect(x: 1527, y: 0, width: 38, height: 37), width: 22, height: 22))
    #expect(launcher == CGRect(x: 1535, y: 7.5, width: 22, height: 22))
    let mirror = try #require(NativeMenuBarController.controlButtonFrame(
      in: CGRect(x: -1093, y: -1440, width: 2578, height: 24), width: 2562, height: 32))
    #expect(mirror == CGRect(x: -1085, y: -1440, width: 2562, height: 24))
    #expect(mirror.maxX == 1477)
  }

  @Test("Requested content is unavailable until its native status window has expanded")
  func rejectsUnallocatedControlContent() {
    let compact = CGRect(x: 1132, y: 0, width: 18, height: 37)
    #expect(NativeMenuBarController.controlButtonFrame(in: compact, width: 2562, height: 22) == nil)
    for size in [CGSize(width: 0, height: 22), CGSize(width: 2, height: 0),
      CGSize(width: CGFloat.infinity, height: 22), CGSize(width: 2, height: CGFloat.nan)] {
      #expect(NativeMenuBarController.controlButtonFrame(in: compact,
        width: size.width, height: size.height) == nil)
    }
  }

  @Test("A wide control belongs to the menu row containing its right edge")
  func liveControlDisplay() {
    let rows: [(display: UInt32, frame: CGRect)] = [
      (1, CGRect(x: 0, y: 0, width: 1728, height: 37)),
      (2, CGRect(x: -1920, y: 0, width: 1920, height: 24)),
      (3, CGRect(x: 0, y: -1440, width: 2560, height: 24)),
      (4, CGRect(x: 2500, y: -900, width: 1800, height: 24)),
    ]
    // Most of this expanded window lies on display 2; its recovery edge remains on display 1.
    #expect(NativeMenuBarController.controlDisplay(
      for: CGRect(x: -1428, y: 0, width: 2578, height: 37), menuBarRows: rows) == 1)
    #expect(NativeMenuBarController.controlDisplay(
      for: CGRect(x: -1093, y: -1440, width: 2578, height: 24), menuBarRows: rows) == 3)
    #expect(NativeMenuBarController.controlDisplay(
      for: CGRect(x: 2400, y: -900, width: 250, height: 24), menuBarRows: rows) == 4)
    for unmatched in [
      CGRect(x: 1100, y: 100, width: 18, height: 24),
      CGRect(x: 3000, y: 0, width: 18, height: 24),
      CGRect(x: -100, y: 0, width: 100, height: 24), // Right edge shared by two rows.
    ] {
      #expect(NativeMenuBarController.controlDisplay(for: unmatched, menuBarRows: rows) == nil)
    }
    #expect(NativeMenuBarController.controlDisplay(
      for: CGRect(x: 1100, y: 0, width: 18, height: 24), menuBarRows: []) == nil)
  }

  @Test("An external display's control retains its own window identity and button geometry")
  func mirroredControlGeometry() throws {
    let home = NativeMenuBarController.ControlWindow(id: 10, display: 1,
      frame: CGRect(x: 1400, y: 860, width: 28, height: 40), isVisible: true)
    let button = CGRect(x: 1402, y: 868, width: 24, height: 32)
    // Display layouts can put the mirror to the left, right, or above home.
    for origin in [CGPoint(x: -60, y: 876), CGPoint(x: 2500, y: 876), CGPoint(x: 1400, y: 1776)] {
      let mirror = NativeMenuBarController.ControlWindow(id: 20, display: 2,
        frame: CGRect(origin: origin, size: CGSize(width: 28, height: 24)), isVisible: true)
      let geometry = try #require(NativeMenuBarController.controlGeometry(
        home: home, button: button, on: 2, statusWindows: [home, mirror]))
      #expect(geometry.windowID == 20)
      #expect(geometry.button == CGRect(x: origin.x + 2, y: origin.y, width: 24, height: 24))
    }
    let geometry = try #require(NativeMenuBarController.controlGeometry(
      home: home, button: button, on: 1, statusWindows: []))
    #expect(geometry.windowID == home.id)
    #expect(geometry.button == button)
  }

  @Test("Control geometry distinguishes an unavailable mirror from ambiguous mirrors")
  func rejectsUnreliableControlMirrors() {
    let home = NativeMenuBarController.ControlWindow(id: 10, display: 1,
      frame: CGRect(x: 1400, y: 860, width: 28, height: 40), isVisible: true)
    let button = CGRect(x: 1402, y: 868, width: 24, height: 32)
    func mirror(_ id: UInt32, display: UInt32 = 2, width: Double = 28, visible: Bool = true)
      -> NativeMenuBarController.ControlWindow {
      .init(id: id, display: display,
        frame: CGRect(x: 2500, y: 876, width: width, height: 24), isVisible: visible)
    }
    let cases: [([NativeMenuBarController.ControlWindow], DiagnosticHistory.ControlGeometryRefusal.Check)] = [
      ([], .mirrorUnavailable), ([home], .mirrorUnavailable), ([mirror(20, display: 3)], .mirrorUnavailable),
      ([mirror(20, width: 18)], .mirrorUnavailable), ([mirror(20, visible: false)], .mirrorUnavailable),
      ([mirror(20), mirror(21)], .mirrorAmbiguous),
    ]
    for (candidates, expected) in cases {
      var refusals: [DiagnosticHistory.ControlGeometryRefusal.Check] = []
      #expect(NativeMenuBarController.controlGeometry(
        home: home, button: button, on: 2, statusWindows: candidates, reportRefusal: { refusals.append($0) }) == nil)
      #expect(refusals == [expected])
    }
  }

  @Test("An offscreen home control cannot supply a stale separator position")
  func rejectsOffscreenHomeControl() throws {
    // Captured while DockDoor occupied the hidden separator's old native slot.
    let frame = CGRect(x: 1121, y: 0, width: 18, height: 37)
    let button = try #require(NativeMenuBarController.controlButtonFrame(in: frame, width: 2, height: 22))
    #expect(button == CGRect(x: 1129, y: 7.5, width: 2, height: 22))
    let hidden = NativeMenuBarController.ControlWindow(id: 37020, display: 1,
      frame: frame, isVisible: false)
    var refusals: [DiagnosticHistory.ControlGeometryRefusal.Check] = []
    #expect(NativeMenuBarController.controlGeometry(home: hidden, button: button,
      on: 1, statusWindows: [hidden], reportRefusal: { refusals.append($0) }) == nil)
    #expect(refusals == [.homeOffscreen])

    let visible = NativeMenuBarController.ControlWindow(id: hidden.id, display: 1,
      frame: frame, isVisible: true)
    #expect(NativeMenuBarController.controlGeometry(home: visible, button: button,
      on: 1, statusWindows: [visible], reportRefusal: { refusals.append($0) })?.windowID == visible.id)
    #expect(refusals == [.homeOffscreen])

    let mirror = NativeMenuBarController.ControlWindow(id: 37021, display: 2,
      frame: CGRect(x: 1400, y: -1440, width: 18, height: 24), isVisible: true)
    #expect(NativeMenuBarController.controlGeometry(home: hidden, button: button,
      on: 2, statusWindows: [hidden, mirror])?.windowID == mirror.id)
  }

  @Test("Unverified boundary overlap retains automatic layout recovery without moving a source")
  func overlappingPlacementRequiresFreshInventory() throws {
    // The automatic recovery stopped permanently on these frames at 16:33:17.
    let divider = ItemFrame(x: 1129, y: 7.5, width: 2, height: 22)
    let source = ItemFrame(x: 1108, y: 6.5, width: 24, height: 24)
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try NativeMenuBarController.checkedHiddenSide(source, boundary: divider)
    }
    #expect(try NativeMenuBarController.checkedHiddenSide(
      ItemFrame(x: 1104, y: 6.5, width: 24, height: 24), boundary: divider))
    #expect(try !NativeMenuBarController.checkedHiddenSide(
      ItemFrame(x: 1132, y: 6.5, width: 24, height: 24), boundary: divider))
  }

  @Test("An expanded separator may be offscreen while its launcher remains visible")
  func acceptsOffscreenExpandedSeparator() throws {
    let home = NativeMenuBarController.ControlWindow(id: 10, display: 1,
      frame: CGRect(x: -607, y: 0, width: 1746, height: 37), isVisible: false)
    let button = try #require(NativeMenuBarController.controlButtonFrame(
      in: home.frame, width: 1730, height: 22))
    #expect(NativeMenuBarController.controlGeometry(home: home, button: button,
      on: 1, statusWindows: [home], allowingOffscreen: true)?.windowID == home.id)
    #expect(NativeMenuBarController.controlGeometry(home: home, button: button,
      on: 1, statusWindows: [home]) == nil)

    let mirror = NativeMenuBarController.ControlWindow(id: 20, display: 2,
      frame: CGRect(x: -400, y: -1440, width: 1746, height: 24), isVisible: false)
    #expect(NativeMenuBarController.controlGeometry(home: home, button: button,
      on: 2, statusWindows: [home, mirror], allowingOffscreen: true)?.windowID == mirror.id)
    #expect(NativeMenuBarController.controlGeometry(home: home, button: button,
      on: 2, statusWindows: [home, mirror]) == nil)
    let compact = NativeMenuBarController.ControlWindow(id: mirror.id, display: 2,
      frame: CGRect(x: 1328, y: -1440, width: 18, height: 24), isVisible: false)
    #expect(NativeMenuBarController.controlGeometry(home: home, button: button,
      on: 2, statusWindows: [home, compact], allowingOffscreen: true) == nil)
  }

  @Test("A mirror is unavailable until its status window finishes expanding")
  func waitsForExpandedMirrorGeometry() throws {
    let home = NativeMenuBarController.ControlWindow(id: 10, display: 1,
      frame: CGRect(x: -1428, y: 0, width: 2578, height: 37), isVisible: true)
    let button = CGRect(x: -1420, y: 7.5, width: 2562, height: 22)
    let compact = NativeMenuBarController.ControlWindow(id: 20, display: 2,
      frame: CGRect(x: 1467, y: -1440, width: 18, height: 24), isVisible: true)
    #expect(NativeMenuBarController.controlGeometry(home: home, button: button,
      on: 2, statusWindows: [compact]) == nil)
    let expanded = NativeMenuBarController.ControlWindow(id: 20, display: 2,
      frame: CGRect(x: -1093, y: -1440, width: 2578, height: 24), isVisible: true)
    let geometry = try #require(NativeMenuBarController.controlGeometry(home: home,
      button: button, on: 2, statusWindows: [expanded]))
    #expect(geometry.windowID == 20)
    #expect(geometry.button.maxX == 1477)
  }

  @Test("A stale ranked proxy cannot activate the sibling that inherited its rank")
  func rejectsReassignedSiblingIdentity() throws {
    func siblings(_ windows: [UInt32]) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify(windows.enumerated().map { index, window in
        observation(bundle: "example.pair", x: 1150 + Double(index) * 28, window: window)
      })
    }
    let original = try #require(siblings([10, 20]).first { $0.identity.persistentKey == "example.pair#w0" })
    let replacement = try #require(siblings([20, 30]).first { $0.identity.persistentKey == "example.pair#w0" })
    #expect(NativeMenuBarController.preservesSourceIdentity(original: original, current: original))
    #expect(!NativeMenuBarController.preservesSourceIdentity(original: original, current: replacement))
    // Once a new inventory is accepted, a new user action binds that inventory.
    #expect(NativeMenuBarController.preservesSourceIdentity(original: replacement, current: replacement))
    let missingWindow = ClassifiedSourceItem(
      observation: observation(bundle: "example.pair", x: 1150),
      identity: original.identity, manageability: original.manageability)
    #expect(!NativeMenuBarController.preservesSourceIdentity(original: original, current: missingWindow))
  }

  @Test("A cached Dropdown selection follows only an unchanged copy on a verified row switch",
    arguments: ["same", "shift", "renamed", "relaunch", "unbound", "lost", "missing", "replacement",
      "notSwitched", "copy", "newCopy", "newOwner", "resized", "aligned", "overlap", "third", "wrongFrame",
      "visible", "duplicate", "changedCopy", "reordered"])
  func cachedProxySelection(_ scenario: String) throws {
    let bundle = "example.single"
    func item(_ window: UInt32?, y: Double, x: Double = -900, pid: Int32 = 100,
      name: String? = nil, visible: Bool = false) throws -> ClassifiedSourceItem {
      try #require(IdentityAssessor().classify([observation(bundle: bundle, x: x, y: y,
        isOnscreen: visible, window: window, identifier: name, pid: pid)]).first)
    }
    func binding(_ id: UInt32, y: Double = 0, x: Double = -900, pid: Int32 = 100,
      width: Double = 24) -> StatusWindowState {
      .init(processIdentifier: pid, windowIdentifier: id,
        frame: .init(x: x, y: y, width: width, height: 24), isOnscreen: false)
    }
    let y: Double = scenario == "aligned" ? 0 : scenario == "overlap" ? -12 : -1080
    var before = [binding(10), binding(20, y: y)]
    var after = before
    let original = try item(scenario == "unbound" ? nil : 10, y: 0)
    var next = try item(20, y: y)
    var retry = true
    switch scenario {
    case "same": next = original
    case "shift": next = try item(10, y: 0, x: -838)
    case "renamed": next = try item(10, y: 0, name: "other")
    case "relaunch": next = try item(10, y: 0, pid: 101)
    case "lost": next = try item(nil, y: 0)
    case "missing": after.removeFirst()
    case "replacement": next = try item(20, y: 0); retry = false
    case "notSwitched": retry = false
    case "newCopy": before.removeLast()
    case "newOwner": after[1] = binding(20, y: y, pid: 101)
    case "resized": after[0] = binding(10, width: 36)
    case "third": before.append(binding(30, y: y, x: -820)); after = before
    case "wrongFrame": next = try item(20, y: y, x: -820)
    case "visible": next = try item(20, y: y, visible: true)
    case "duplicate": before.append(binding(10)); after = before
    case "changedCopy": next = try item(20, y: y, name: "other")
    case "reordered": after.reverse()
    default: break
    }
    let allowed = NativeMenuBarController.preservesProxySelection(original: original, current: next,
      beforeRowChange: retry ? before : nil, afterRowChange: after)
    #expect(allowed == ["same", "shift", "copy", "reordered"].contains(scenario))
    #expect(NativeMenuBarController.preservesProxySelection(original: next, current: next) == (scenario != "lost"))
  }

  @Test("A display switch can follow an unchanged hidden copy despite a stale onscreen flag",
    arguments: ["main", "upper", "reversed", "noSwitch", "noDisplays", "aligned", "intersects",
      "visibleRow", "flagChanged", "mismatch", "clipped", "moved", "replaced", "swapped",
      "thirdDisplay", "thirdUnknown", "thirdVisible", "thirdMoved", "sideBySide", "sideBySideShift"])
  func hiddenProxyAcrossDisplays(_ change: String) {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let upper = CGRect(x: -700, y: -1692, width: 3008, height: 1692)
    var displays = [main, upper]
    let lowerFrame = ItemFrame(x: -1856, y: 0, width: 38, height: 37)
    let adjacent = change.hasPrefix("sideBySide")
    if adjacent { displays = [main, CGRect(x: 1728, y: 0, width: 1440, height: 900)] }
    let upperFrame = ItemFrame(x: adjacent ? (change == "sideBySide" ? -416 : -415) : (change == "clipped" ? 800 : -1278),
      y: adjacent ? 0 : -1692, width: 38, height: 24)
    func copy(_ id: UInt32, _ frame: ItemFrame, _ visible: Bool) -> StatusWindowState {
      .init(processIdentifier: 100, windowIdentifier: id, frame: frame, isOnscreen: visible,
        menuBarRow: change == "visibleRow" && id == 10 ? ItemFrame(main) : nil)
    }
    let staleMain = change != "upper"
    let lower = IdentityAssessor().classify([observation(bundle: "example.single", x: -1849, y: 6.5,
      isOnscreen: staleMain, window: 10)])[0]
    let higher = IdentityAssessor().classify([observation(bundle: "example.single", x: upperFrame.x + 7, y: upperFrame.y,
      isOnscreen: !staleMain, window: 11)])[0]
    var before = [copy(10, lowerFrame, staleMain), copy(11, upperFrame, !staleMain)]
    if change.hasPrefix("third") {
      if change != "thirdUnknown" { displays.append(CGRect(x: 0, y: 1117, width: 1440, height: 900)) }
      before.append(copy(12, .init(x: change == "thirdVisible" ? 890 : -1600, y: 1117, width: 38, height: 24), true))
    }
    var after = before
    switch change {
    case "noDisplays": displays = []
    case "aligned": displays.append(CGRect(x: 1728, y: 0, width: 1400, height: 900))
    case "intersects": displays.append(CGRect(x: -1920, y: 1, width: 1920, height: 1080))
    case "flagChanged": after[0] = copy(10, lowerFrame, false)
    case "mismatch": after[1] = copy(11, upperFrame, true)
    case "moved": after[0] = copy(10, .init(x: -1855, y: 0, width: 38, height: 37), true)
    case "replaced": after[0] = copy(12, lowerFrame, true)
    case "swapped": after = [copy(10, upperFrame, true), copy(11, lowerFrame, false)]
    case "thirdMoved": after[2] = copy(12, .init(x: -1601, y: 1117, width: 38, height: 24), true)
    default: break
    }
    let result = NativeMenuBarController.preservesProxySelection(
      original: change == "reversed" ? higher : lower, current: change == "reversed" ? lower : higher,
      beforeRowChange: change == "noSwitch" ? nil : before, afterRowChange: after, displays: displays)
    #expect(result == ["main", "upper", "reversed", "clipped", "flagChanged", "aligned", "thirdDisplay",
      "sideBySide"].contains(change))
  }

  @Test("A fresh Accessibility activation can follow two existing hidden windows exchanging exact slots",
    arguments: ["exchanged", "bitMoved", "noBaseline", "incomplete", "newID", "extra", "duplicate", "newPID",
      "sibling", "resized", "moved", "visible", "differentAX", "differentRow", "mouse", "secondary",
      "thirdDisplay", "thirdChanged", "thirdSibling", "thirdVisible", "sideBySide", "sideBySideShift"])
  func hiddenWindowExchange(_ change: String) {
    var displays = [CGRect(x: 0, y: 0, width: 1728, height: 1117),
      CGRect(x: -700, y: -1692, width: 3008, height: 1692)]
    let main = ItemFrame(x: -1856, y: 0, width: 38, height: 37)
    var upper = ItemFrame(x: change == "visible" ? 100 : -1278,
      y: change == "sibling" ? 0 : -1692, width: 38, height: 24)
    if change.hasPrefix("sideBySide") {
      displays[1] = CGRect(x: 1728, y: 0, width: 1440, height: 900)
      upper = ItemFrame(x: change == "sideBySide" ? -416 : -415, y: 0, width: 38, height: 24)
    }
    func copy(_ id: UInt32, _ frame: ItemFrame, _ visible: Bool) -> StatusWindowState {
      .init(processIdentifier: 100, windowIdentifier: id, frame: frame, isOnscreen: visible)
    }
    var before = [copy(370, main, true), copy(371, upper, false)]
    let selected: UInt32 = change == "newID" ? 372 : 371
    let onscreen = change == "bitMoved"
    var after = [copy(selected, main, onscreen), copy(370, upper, !onscreen)]
    if change.hasPrefix("third") {
      displays.append(CGRect(x: 0, y: 1117, width: 1440, height: 900))
      let third = ItemFrame(x: change == "thirdVisible" ? 890 : -1600, y: change == "thirdSibling" ? 0 : 1117,
        width: 38, height: 24)
      before.append(copy(373, third, true))
      after.append(copy(change == "thirdChanged" ? 374 : 373, third, true))
    }
    switch change {
    case "extra": after.append(copy(372, upper, false))
    case "duplicate": after.append(after[1])
    case "resized": after[1] = copy(370, .init(x: -1278, y: -1692, width: 39, height: 24), true)
    case "moved": after[1] = copy(370, .init(x: -1277, y: -1692, width: 38, height: 24), true)
    default: break
    }
    let old = IdentityAssessor().classify([observation(bundle: "example.single", x: -1849, y: 6.5,
      isOnscreen: true, window: 370)])[0]
    let current = IdentityAssessor().classify([observation(bundle: "example.single", x: -1849,
      y: change == "differentRow" ? -1692 : 6.5, isOnscreen: onscreen, window: selected,
      identifier: change == "differentAX" ? "other" : nil, pid: change == "newPID" ? 101 : 100)])[0]
    let snapshot = InventorySnapshot(capturedAt: Date(), permission: .granted,
      completeness: change == "incomplete" ? .incomplete : .complete, items: [current],
      statusWindows: after, warnings: [], metrics: .init(durationMilliseconds: 1,
        inspectedApplicationCount: 1, sourceItemCount: 1))
    let activation: NativeMenuBarController.Activation = change == "mouse" ? .mouse
      : (change == "secondary" ? .secondary : .primary)
    #expect(!NativeMenuBarController.preservesProxySelection(original: old, current: current))
    let verified = (try? NativeMenuBarController.validateProxySelection(old, in: snapshot,
      beforeWindowSwap: change == "noBaseline" ? nil : before, activation: activation, displays: displays)) != nil
    #expect(verified == ["exchanged", "bitMoved", "thirdDisplay", "secondary", "sideBySide"].contains(change))
  }

  @Test("Stable AX sibling keys survive window replacement but never process replacement")
  func preservesAXSiblingIdentity() throws {
    func sibling(window: UInt32, pid: Int32) throws -> ClassifiedSourceItem {
      let items = IdentityAssessor().classify([
        observation(bundle: "example.pair", x: 1150, window: window, identifier: "primary", pid: pid),
        observation(bundle: "example.pair", x: 1180, window: window + 1, identifier: "secondary", pid: pid),
      ])
      return try #require(items.first { $0.identity.persistentKey == "example.pair#ax:primary" })
    }
    let original = try sibling(window: 10, pid: 100)
    #expect(NativeMenuBarController.preservesSourceIdentity(
      original: original, current: try sibling(window: 20, pid: 100)))
    #expect(NativeMenuBarController.preservesProxySelection(
      original: original, current: try sibling(window: 20, pid: 100)))
    #expect(!NativeMenuBarController.preservesSourceIdentity(
      original: original, current: try sibling(window: 20, pid: 200)))
  }

  @Test("Launcher stays completely visible to the right of the separator")
  func launcherVisibility() {
    #expect(NativeMenuBarController.launcherIsSafe(
      launcher, boundary: boundary, safeFrame: safeFrame, expanded: false))

    for unsafeLauncher in [
      ItemFrame(x: 890, y: 0, width: 24, height: 24), // Across the notch edge.
      ItemFrame(x: 1430, y: 0, width: 24, height: 24), // Across the screen edge.
      ItemFrame(x: 1220, y: 0, width: 24, height: 24), // Overlapping the separator.
      ItemFrame(x: 1240, y: 24, width: 24, height: 24), // Different menu-bar row.
      ItemFrame(x: 1240, y: 0, width: 0, height: 24),
    ] {
      #expect(!NativeMenuBarController.launcherIsSafe(
        unsafeLauncher, boundary: boundary, safeFrame: safeFrame, expanded: false))
    }
    #expect(!NativeMenuBarController.launcherIsSafe(
      launcher, boundary: ItemFrame(x: 890, y: 0, width: 18, height: 24),
      safeFrame: safeFrame, expanded: false))
  }

  @Test("A two-point invisible boundary preserves safe placement without an icon-sized gap")
  func compactInvisibleBoundary() {
    let compact = ItemFrame(x: 1238, y: 0, width: 2, height: 24)
    let hidden = observation(bundle: "example.hidden", x: 1214)
    #expect(NativeMenuBarController.launcherIsSafe(
      launcher, boundary: compact, safeFrame: safeFrame, expanded: false))
    #expect(NativeMenuBarController.hiddenSide(hidden.frame!, boundary: compact) == true)
    #expect(NativeMenuBarController.hiddenSide(launcher, boundary: compact) == false)
    #expect(NativeMenuBarController.hiddenSide(
      ItemFrame(x: 1237, y: 0, width: 4, height: 24), boundary: compact) == nil)
    let inventory = IdentityAssessor().classify([hidden])
    #expect(NativeMenuBarController.canConceal(inventory, allowedKeys: ["example.hidden"],
      boundary: compact, safeFrame: safeFrame))
    #expect(!NativeMenuBarController.canConceal(inventory, allowedKeys: [],
      boundary: compact, safeFrame: safeFrame))
  }

  @Test("Expanded separator may extend offscreen only while its recovery edge remains visible")
  func expandedRecoveryEdge() {
    let expanded = ItemFrame(x: -218, y: 0, width: 1458, height: 24)
    #expect(NativeMenuBarController.launcherIsSafe(
      launcher, boundary: expanded, safeFrame: safeFrame, expanded: true))
    #expect(!NativeMenuBarController.launcherIsSafe(
      launcher, boundary: expanded, safeFrame: safeFrame, expanded: false))
    #expect(!NativeMenuBarController.launcherIsSafe(
      launcher, boundary: ItemFrame(x: -540, y: 0, width: 1440, height: 24),
      safeFrame: safeFrame, expanded: true))
  }

  @Test("Only whole items on the same row have a known separator side")
  func sourceItemSides() {
    #expect(NativeMenuBarController.hiddenSide(
      ItemFrame(x: 1198, y: 0, width: 24, height: 24), boundary: boundary) == true)
    #expect(NativeMenuBarController.hiddenSide(launcher, boundary: boundary) == false)

    for uncertain in [
      ItemFrame(x: 1210, y: 0, width: 24, height: 24),
      ItemFrame(x: 1198, y: 24, width: 24, height: 24),
      ItemFrame(x: .nan, y: 0, width: 24, height: 24),
      ItemFrame(x: 1198, y: 0, width: 0, height: 24),
    ] {
      #expect(NativeMenuBarController.hiddenSide(uncertain, boundary: boundary) == nil)
    }
    #expect(NativeMenuBarController.hiddenSide(
      ItemFrame(x: -260, y: 0, width: 24, height: 24),
      boundary: ItemFrame(x: -218, y: 0, width: 1458, height: 24)) == true)
  }

  @Test("A fresh inventory must keep new, duplicate, system, and partly visible items safe")
  func validatesInventoryBeforeConcealing() {
    let hidden = observation(bundle: "example.hidden", x: 1198)
    let system = observation(bundle: "com.apple.controlcenter", x: 1280)
    let allowed: Set<String> = ["example.hidden", "com.apple.controlcenter"]
    let assessor = IdentityAssessor()
    #expect(NativeMenuBarController.canConceal(
      assessor.classify([hidden, system]), allowedKeys: allowed,
      boundary: boundary, safeFrame: safeFrame))
    #expect(NativeMenuBarController.canConceal(
      assessor.classify([hidden, system,
        observation(bundle: "com.apple.controlcenter", x: 1304)]),
      allowedKeys: allowed, boundary: boundary, safeFrame: safeFrame))

    for unsafeInventory in [
      [hidden, observation(bundle: "example.new", x: 1170)],
      [hidden, observation(bundle: "example.hidden", x: 1170)],
      [hidden, observation(bundle: "com.apple.controlcenter", x: 1170)],
      [observation(bundle: "example.hidden", x: 880)],
    ] {
      #expect(!NativeMenuBarController.canConceal(
        assessor.classify(unsafeInventory), allowedKeys: allowed,
        boundary: boundary, safeFrame: safeFrame))
    }
  }

  @Test("Verified visibility excludes offscreen, clipped, hidden-side, and unsafe items")
  func verifiedVisibility() {
    let display = ItemFrame(x: 0, y: 0, width: 1440, height: 900)
    func visible(_ item: RawSourceItemObservation) -> Bool {
      NativeMenuBarController.isVerifiedVisible(item, boundary: boundary, safeFrame: safeFrame, displayFrame: display)
    }
    #expect(visible(observation(bundle: "example.bar", x: 1300)))
    #expect(!visible(observation(bundle: "example.bar", x: -4096)))
    #expect(!visible(observation(bundle: "example.bar", x: 1300, isOnscreen: false)))
    #expect(!visible(observation(bundle: "example.bar", x: 1100)))
    #expect(!visible(observation(bundle: "example.bar", x: 880)))
    #expect(!visible(observation(bundle: "example.bar", x: 1230)))
  }

  @Test("A visible-side system window extending past the display edge does not block concealment")
  func visibleSystemWindowEdgeOverflow() throws {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let divider = ItemFrame(x: 1126, y: 7.5, width: 2, height: 22)
    let safe = NativeMenuBarController.menuBarSafeFrame(
      horizontalArea: ItemFrame(x: 956, y: 0, width: 772, height: 32),
      controlWindow: CGRect(x: 1120, y: 0, width: 38, height: 37))
    func inventory(x: Double, y: Double = 7.5) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify([RawSourceItemObservation(
        runtimeID: "769:window:30", processIdentifier: 769, bundleIdentifier: nil,
        applicationName: nil, role: "UnverifiedStatusWindow",
        frame: ItemFrame(x: x, y: y, width: 135, height: 22), actions: [],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: true,
        statusWindowIdentifier: 30)])
    }
    // Captured after display-change recovery failed: Control Center extended two
    // points past the 1728-point display while remaining right of the divider.
    let systemWindow = inventory(x: 1595)
    let item = try #require(systemWindow.first)
    #expect(item.identity.persistentKey == nil)
    #expect(item.manageability == .protected)
    let frame = try #require(item.observation.frame)
    for boundary in [divider, ItemFrame(x: -1434, y: 7.5, width: 2562, height: 22)] {
      #expect(NativeMenuBarController.hiddenSide(frame, boundary: boundary) == false)
      #expect(NativeMenuBarController.visibleSideIsSafe(frame, safeFrame: safe))
      #expect(!NativeMenuBarController.isVerifiedVisible(item.observation,
        boundary: boundary, safeFrame: safe, displayFrame: display))
    }
    #expect(NativeMenuBarController.canConceal(systemWindow, allowedKeys: [],
      boundary: divider, safeFrame: safe, displayFrame: display))
    for unsafe in [inventory(x: -2), inventory(x: 1595, y: 40), inventory(x: 1100)] {
      #expect(!NativeMenuBarController.canConceal(unsafe, allowedKeys: [],
        boundary: divider, safeFrame: safe, displayFrame: display))
    }
  }

  @Test("A lifted status item stays on the visible side but is not a safe action target")
  func liftedStatusItem() throws {
    let divider = ItemFrame(x: -620, y: 7.5, width: 1730, height: 22)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    for (x, y) in [(1157.0, -1.5), (1137.0, -5.5)] {
      let item = observation(bundle: "example.bar", x: x, y: y, width: 36, isOnscreen: true, window: 10)
      let frame = try #require(item.frame)
      #expect(NativeMenuBarController.observedHiddenSide(of: item, boundary: divider, safeFrame: safe, commandDrag: true) == false)
      #expect(NativeMenuBarController.observedHiddenSide(of: item, boundary: divider, safeFrame: safe, commandDrag: false) == nil)
      #expect(!NativeMenuBarController.visibleSideIsSafe(frame, safeFrame: safe))
      #expect(!NativeMenuBarController.isVerifiedVisible(item, boundary: divider, safeFrame: safe, displayFrame: display))
      #expect(!NativeMenuBarController.canConceal(IdentityAssessor().classify([item]),
        allowedKeys: [], boundary: divider, safeFrame: safe, displayFrame: display))
    }
  }

  @Test("Command-drag polling still rejects uncertain windows and separator overlap")
  func commandDragSafety() {
    func side(x: Double = 1300, y: Double = -5, visible: Bool? = true, window: UInt32? = 10) -> Bool? {
      let item = observation(bundle: "example.bar", x: x, y: y, isOnscreen: visible, window: window)
      return NativeMenuBarController.observedHiddenSide(of: item, boundary: boundary, safeFrame: safeFrame, commandDrag: true)
    }
    #expect(side() == false)
    #expect(side(window: nil) == nil)
    #expect(side(visible: false) == nil)
    #expect(side(visible: nil) == nil)
    #expect(side(x: 1230) == nil)
    #expect(side(x: 1430) == nil)
    #expect(side(y: -24) == nil)
    #expect(side(y: .nan) == nil)
    #expect(side(x: 1100) == true)
  }

  @Test("Visible-side safety retains valid leading-edge and full-row geometry")
  func visibleSideSafetyGuards() {
    for frame in [
      ItemFrame(x: 1300, y: 0, width: 0, height: 24),
      ItemFrame(x: .nan, y: 0, width: 24, height: 24),
      ItemFrame(x: 1300, y: 0, width: .infinity, height: 24),
      ItemFrame(x: 1300, y: -1, width: 24, height: 24),
      ItemFrame(x: 1300, y: 1, width: 24, height: 24),
      ItemFrame(x: 899, y: 0, width: 24, height: 24),
      ItemFrame(x: 1440, y: 0, width: 24, height: 24),
    ] {
      #expect(!NativeMenuBarController.visibleSideIsSafe(frame, safeFrame: safeFrame))
    }
  }

  @Test("Each hidden sibling needs its own assignment")
  func siblingsNeedIndividualAssignments() {
    let assessor = IdentityAssessor()
    let siblings = assessor.classify([
      observation(bundle: "example.pair", x: 1150, window: 10),
      observation(bundle: "example.pair", x: 1180, window: 11),
    ])
    #expect(siblings.compactMap(\.identity.persistentKey) == ["example.pair#w0", "example.pair#w1"])
    #expect(NativeMenuBarController.canConceal(siblings,
      allowedKeys: ["example.pair#w0", "example.pair#w1"], boundary: boundary, safeFrame: safeFrame))
    #expect(!NativeMenuBarController.canConceal(siblings,
      allowedKeys: ["example.pair#w1"], boundary: boundary, safeFrame: safeFrame))
    #expect(!NativeMenuBarController.canConceal(siblings,
      allowedKeys: ["example.pair"], boundary: boundary, safeFrame: safeFrame))
  }

  @Test("Already offscreen sources do not block concealment, but visible unsafe geometry does")
  func distinguishesOffscreenSources() {
    let display = ItemFrame(x: 0, y: 0, width: 1440, height: 900)
    let hidden = observation(bundle: "example.hidden", x: 1198)
    let assessor = IdentityAssessor()
    #expect(NativeMenuBarController.canConceal(
      assessor.classify([hidden, observation(bundle: "example.unassigned", x: -4096)]),
      allowedKeys: ["example.hidden"], boundary: boundary,
      safeFrame: safeFrame, displayFrame: display))

    for unsafeX in [-12.0, 880, Double.nan] {
      #expect(!NativeMenuBarController.canConceal(
        assessor.classify([hidden, observation(bundle: "example.unassigned", x: unsafeX)]),
        allowedKeys: ["example.hidden"], boundary: boundary,
        safeFrame: safeFrame, displayFrame: display))
    }
    #expect(NativeMenuBarController.outsideDisplay(
      ItemFrame(x: -24, y: 0, width: 24, height: 24), display: display))
    #expect(!NativeMenuBarController.outsideDisplay(
      ItemFrame(x: -24, y: 0, width: 0, height: 24), display: display))
  }

  @Test("Only confirmed offscreen items on this display's menu row count as already clipped")
  func validatesClippedVisibility() {
    let display = ItemFrame(x: 0, y: 0, width: 1440, height: 900)
    let assessor = IdentityAssessor()
    let hidden = observation(bundle: "example.hidden", x: 1198)
    for visibility: Bool? in [false, true, nil] {
      let clipped = observation(bundle: "example.clipped", x: 880, isOnscreen: visibility)
      #expect(NativeMenuBarController.isClipped(
        clipped, boundary: boundary, displayFrame: display) == (visibility == false))
      #expect(NativeMenuBarController.canConceal(
        assessor.classify([hidden, clipped]), allowedKeys: ["example.hidden"],
        boundary: boundary, safeFrame: safeFrame, displayFrame: display) == (visibility == false))
    }
    let wrongRow = observation(bundle: "example.clipped", x: 880, y: 24, isOnscreen: false)
    #expect(!NativeMenuBarController.isClipped(wrongRow, boundary: boundary, displayFrame: display))
    #expect(!NativeMenuBarController.canConceal(
      assessor.classify([hidden, wrongRow]), allowedKeys: ["example.hidden"],
      boundary: boundary, safeFrame: safeFrame, displayFrame: display))
    #expect(!NativeMenuBarController.isClipped(
      observation(bundle: "example.clipped", x: 3000, isOnscreen: false),
      boundary: boundary, displayFrame: display))
  }

  @Test("A separator that overshoots a hidden neighbor moves back without swapping sources")
  func separatorOvershoot() throws {
    let divider = ItemFrame(x: 1064, y: 7.5, width: 2, height: 22)
    let hidden = observation(bundle: "example.hidden", x: 1081, y: 6.5, isOnscreen: true)
    let previous = observation(bundle: "example.previous", x: 1014, isOnscreen: true, pid: 101)
    let fixed = observation(bundle: "com.apple.fixed", x: 1112, isOnscreen: true, window: 12, pid: 102)
    let next = observation(bundle: "example.next", x: 1150, isOnscreen: true, pid: 103)
    func run(_ observations: [RawSourceItemObservation], allowed: Set<String>) ->
      (count: Int, anchor: RawSourceItemObservation?)? {
      NativeMenuBarController.adjacentHiddenRun(in: IdentityAssessor().classify(observations),
        hiddenKeys: allowed, boundary: divider, launcher: launcher,
        safeFrame: ItemFrame(x: 956, y: -1, width: 772, height: 39))
    }
    let all = [next, previous, fixed, hidden]
    let keys: Set = ["example.previous", "example.hidden", "example.next"]
    let correction = try #require(run(all, allowed: keys))
    #expect(correction.count == 1)
    #expect(correction.anchor == fixed)
    #expect(run(all, allowed: ["example.next"]) == nil)
    #expect(run([previous, fixed, next], allowed: keys) == nil)
    let last = try #require(run([previous, next, hidden], allowed: keys))
    #expect(last.count == 2)
    #expect(last.anchor == nil)
  }

  @Test("Clipping on the active row cannot authorize hiding a visible mirror",
    arguments: [false, true])
  func protectsVisibleMirror(underCamera: Bool) throws {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let cutout = ItemFrame(x: 772, y: 0, width: 184, height: 32)
    let divider = ItemFrame(x: 1140, y: 7.5, width: 2, height: 22)
    let source = observation(bundle: "example.disk", x: 839, y: 6.5, width: 39,
      isOnscreen: underCamera, window: 10)
    let items = IdentityAssessor().classify([source])
    let primary = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: 840, y: 0, width: 37, height: 37), isOnscreen: underCamera)
    let row = ItemFrame(x: 1728, y: -356, width: 1920, height: 24)
    let mirror = StatusWindowState(processIdentifier: 100, windowIdentifier: 11,
      frame: ItemFrame(x: 2758, y: -356, width: 37, height: 24), isOnscreen: true, menuBarRow: row)
    func validate(_ windows: [StatusWindowState], allowed: Set<String> = []) throws {
      try NativeMenuBarController.validateConcealment(items, allowedKeys: allowed,
        boundary: divider, safeFrame: safe, displayFrame: display, occlusionFrame: cutout,
        statusWindows: windows)
    }

    try validate([primary])
    try validate([primary, mirror], allowed: ["example.disk"])
    try validate([primary, StatusWindowState(processIdentifier: 200, windowIdentifier: 11,
      frame: mirror.frame, isOnscreen: true, menuBarRow: row)])
    try validate([primary, StatusWindowState(processIdentifier: 100, windowIdentifier: 11,
      frame: mirror.frame, isOnscreen: false)])
    try validate([primary, StatusWindowState(processIdentifier: 100, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: 0, width: 37, height: 37), isOnscreen: true,
      menuBarRow: ItemFrame(x: 0, y: 0, width: 1728, height: 37))])
    do {
      try validate([primary, mirror])
      Issue.record("The expanded separator would take a visible Menu Bar item off both displays")
    } catch {
      #expect(NativeMenuBarController.diagnosticReason(error) == .unsafeConcealment)
    }
  }

  @Test("Resume can return a saved Menu Bar singleton clipped on the compact row")
  func resumeWithClippedMenuBarItem() throws {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let cutout = ItemFrame(x: 772, y: 0, width: 184, height: 32)
    let divider = ItemFrame(x: 1131, y: 7.5, width: 2, height: 22)
    let items = IdentityAssessor().classify([
      observation(bundle: "example.bar", x: 873, y: 6.5, width: 34, isOnscreen: true, window: 10),
      observation(bundle: "example.hidden", x: 1050, y: 6.5, isOnscreen: true, window: 20, pid: 200),
    ])
    let primary = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: 873, y: 0, width: 34, height: 37), isOnscreen: true)
    let mirror = StatusWindowState(processIdentifier: 100, windowIdentifier: 11,
      frame: ItemFrame(x: 2791, y: -356, width: 34, height: 24), isOnscreen: true,
      menuBarRow: ItemFrame(x: 1728, y: -356, width: 1920, height: 24))
    func plan(_ windows: [StatusWindowState], keys: Set<String> = ["example.bar"]) throws -> [ClassifiedSourceItem] {
      try NativeMenuBarController.validateConcealment(items, allowedKeys: ["example.hidden"],
        boundary: divider, safeFrame: safe, displayFrame: display, occlusionFrame: cutout,
        statusWindows: windows, restoringClipped: keys)
    }
    #expect(try plan([primary, mirror]).map(\.observation.statusWindowIdentifier) == [10])
    #expect(try plan([primary]).map(\.observation.statusWindowIdentifier) == [10])
    #expect(try plan([primary], keys: []).isEmpty)
    #expect(throws: (any Error).self) { try plan([]) }
    #expect(throws: (any Error).self) { try plan([primary, mirror], keys: []) }
    #expect(throws: (any Error).self) { try plan([mirror]) }
    #expect(throws: (any Error).self) { try plan([primary, mirror, mirror]) }
    let another = StatusWindowState(processIdentifier: 100, windowIdentifier: 12,
      frame: mirror.frame, isOnscreen: true, menuBarRow: mirror.menuBarRow)
    #expect(throws: (any Error).self) { try plan([primary, mirror, another]) }
  }

  @Test("Two clipped Menu Bar apps must fit together before the divider can expand")
  func resumeWithTwoClippedMenuBarItems() throws {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let row = ItemFrame(x: 1728, y: -356, width: 1920, height: 24)
    let items = IdentityAssessor().classify([
      observation(bundle: "example.left", x: 837, y: 6.5, width: 34, isOnscreen: false, window: 10),
      observation(bundle: "example.right", x: 873, y: 6.5, width: 34, isOnscreen: false, window: 20, pid: 200),
    ])
    let windows = items.flatMap { item -> [StatusWindowState] in
      let source = item.observation
      let x = source.frame!.x
      return [
        StatusWindowState(processIdentifier: source.processIdentifier, windowIdentifier: source.statusWindowIdentifier!,
          frame: ItemFrame(x: x, y: 0, width: 34, height: 37), isOnscreen: false),
        StatusWindowState(processIdentifier: source.processIdentifier, windowIdentifier: source.statusWindowIdentifier! + 1,
          frame: ItemFrame(x: x + 1918, y: row.y, width: 34, height: 24), isOnscreen: true, menuBarRow: row),
      ]
    }
    func plan(x: Double) throws -> [ClassifiedSourceItem] {
      try NativeMenuBarController.validateConcealment(items, allowedKeys: ["example.hidden"],
        boundary: ItemFrame(x: x, y: 7.5, width: 2, height: 22), safeFrame: safe, displayFrame: display,
        statusWindows: windows, restoringClipped: ["example.left", "example.right"])
    }
    #expect(try plan(x: 1131).map(\.observation.statusWindowIdentifier) == [20, 10])
    #expect(throws: (any Error).self) { try plan(x: 1000) }
  }

  @Test("The restored Menu Bar icon must be visible on every original row before accepting concealment")
  func verifiesRestoredMenuBarWindows() {
    let main = ItemFrame(x: 0, y: 0, width: 1728, height: 37)
    let external = ItemFrame(x: 1728, y: -356, width: 1920, height: 24)
    func window(_ id: UInt32, row: ItemFrame, visible: Bool = true) -> StatusWindowState {
      StatusWindowState(processIdentifier: 100, windowIdentifier: id,
        frame: ItemFrame(x: row.maxX - 600, y: row.y, width: 34, height: row.height),
        isOnscreen: visible, menuBarRow: visible ? row : nil)
    }
    let before = [window(10, row: main, visible: false), window(11, row: external)]
    let restored = [window(10, row: main), window(11, row: external)]
    func verified(_ current: [StatusWindowState]) -> Bool {
      NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: current,
        items: [], concealedSources: [:], restoredOwners: [100]) != nil
    }
    #expect(verified(restored))
    #expect(!verified(before))
    #expect(!verified([restored[0]]))
    #expect(!verified([restored[0], window(11, row: external, visible: false)]))
    #expect(!verified([restored[0], window(11, row: main)]))
    #expect(!verified([window(10, row: external), restored[1]]))
    #expect(!verified([restored[0], window(12, row: external)]))
  }

  @Test("An assigned sibling cannot authorize losing a clipped Menu Bar item on a second row")
  func mixedPlacementMirror() throws {
    let items = IdentityAssessor().classify([
      observation(bundle: "example.mixed", x: 840, isOnscreen: false, window: 10, identifier: "keep"),
      observation(bundle: "example.mixed", x: 1100, isOnscreen: true, window: 11, identifier: "hide"),
    ])
    let mirror = StatusWindowState(processIdentifier: 100, windowIdentifier: 12,
      frame: ItemFrame(x: 2200, y: 0, width: 24, height: 24), isOnscreen: true,
      menuBarRow: ItemFrame(x: 1440, y: 0, width: 1920, height: 24))
    func validate(_ allowed: Set<String>) throws {
      try NativeMenuBarController.validateConcealment(items, allowedKeys: allowed,
        boundary: boundary, safeFrame: safeFrame,
        displayFrame: ItemFrame(x: 0, y: 0, width: 1440, height: 900), statusWindows: [mirror])
    }
    try validate(["example.mixed#ax:hide", "example.mixed#ax:keep"])
    #expect(throws: (any Error).self) { try validate(["example.mixed#ax:hide"]) }
  }

  @Test("A whole source under this display's notch is occluded even when WindowServer says onscreen")
  func recognizesPhysicalNotchOcclusion() {
    let display = ItemFrame(x: 0, y: 0, width: 1440, height: 900)
    let cutout = ItemFrame(x: 780, y: 0, width: 120, height: 32)
    for visibility: Bool? in [true, nil] {
      let covered = observation(bundle: "example.covered", x: 840, isOnscreen: visibility)
      #expect(NativeMenuBarController.isClipped(covered, boundary: boundary,
        displayFrame: display, occlusionFrame: cutout))
      #expect(NativeMenuBarController.canConceal(
        IdentityAssessor().classify([covered]), allowedKeys: ["example.covered"],
        boundary: boundary, safeFrame: safeFrame, displayFrame: display, occlusionFrame: cutout))
      #expect(!NativeMenuBarController.isClipped(covered, boundary: boundary, displayFrame: display))
    }

    for uncovered in [
      observation(bundle: "example.touchingLeft", x: 756, isOnscreen: true),
      observation(bundle: "example.touchingRight", x: 900, isOnscreen: true),
      observation(bundle: "example.farLeft", x: 300, isOnscreen: true),
      observation(bundle: "example.wrongRow", x: 840, y: 32, isOnscreen: true),
      observation(bundle: "example.otherDisplay", x: 2280, isOnscreen: true),
    ] {
      #expect(!NativeMenuBarController.isClipped(uncovered, boundary: boundary,
        displayFrame: display, occlusionFrame: cutout))
    }
    let otherDisplay = ItemFrame(x: 1440, y: 0, width: 1440, height: 900)
    #expect(!NativeMenuBarController.isClipped(
      observation(bundle: "example.covered", x: 840, isOnscreen: true), boundary: boundary,
      displayFrame: otherDisplay, occlusionFrame: cutout))
  }

  @Test("A partially notch-covered source uses AX, but concealment still requires a safe assignment")
  func validatesPartiallyOccludedSources() {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let cutout = ItemFrame(x: 772, y: 0, width: 184, height: 32)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 34)
    let divider = ItemFrame(x: 1122, y: 6.5, width: 20, height: 24)
    let assessor = IdentityAssessor()
    let bundle = "example.partial"
    for visibility: Bool? in [true, nil] {
      let partial = observation(bundle: bundle, x: 936, y: 6.5, width: 38, isOnscreen: visibility)
      #expect(NativeMenuBarController.isClipped(partial, boundary: divider,
        displayFrame: display, occlusionFrame: cutout))
      #expect(NativeMenuBarController.canConceal(assessor.classify([partial]),
        allowedKeys: [bundle], boundary: divider, safeFrame: safe,
        displayFrame: display, occlusionFrame: cutout))
      #expect(!NativeMenuBarController.canConceal(assessor.classify([partial]),
        allowedKeys: [], boundary: divider, safeFrame: safe,
        displayFrame: display, occlusionFrame: cutout))
      #expect(!NativeMenuBarController.canConceal(
        assessor.classify([partial, observation(bundle: bundle, x: 1050)]),
        allowedKeys: [bundle], boundary: divider, safeFrame: safe,
        displayFrame: display, occlusionFrame: cutout))
      #expect(!NativeMenuBarController.canConceal(assessor.classify([partial]),
        allowedKeys: [bundle],
        boundary: ItemFrame(x: 960, y: 6.5, width: 20, height: 24), safeFrame: safe,
        displayFrame: display, occlusionFrame: cutout))
    }
    for protected in [
      observation(bundle: "com.apple.protected", x: 936, y: 6.5, width: 38, isOnscreen: true),
      observation(bundle: bundle, x: 936, y: 6.5, width: 38,
        role: "UnverifiedStatusWindow", isOnscreen: true),
    ] {
      #expect(!NativeMenuBarController.canConceal(assessor.classify([protected]),
        allowedKeys: [bundle, "com.apple.protected"], boundary: divider,
        safeFrame: safe, displayFrame: display, occlusionFrame: cutout))
    }
  }

  @Test("Final concealment defers unknown boundary overlap without authorizing hiding")
  func finalConcealmentDefersUnknownGeometry() throws {
    let divider = ItemFrame(x: 1129, y: 7.5, width: 2, height: 22)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let source = IdentityAssessor().classify([
      observation(bundle: "example.hidden", x: 1108, y: 6.5, isOnscreen: true),
    ])
    #expect(!NativeMenuBarController.canConceal(source, allowedKeys: ["example.hidden"],
      boundary: divider, safeFrame: safe))
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try NativeMenuBarController.validateConcealment(source, allowedKeys: ["example.hidden"],
        boundary: divider, safeFrame: safe)
    }
  }

  @Test("A saved hidden window can lose its AX binding during the final row shift")
  func finalConcealmentLosesBindings() throws {
    let divider = ItemFrame(x: 1124, y: 7.5, width: 2, height: 22)
    let safe = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let assessor = IdentityAssessor()
    let keys: Set = ["example.one", "example.two", "example.three"]
    let owners = keys.sorted()
    let before = assessor.classify(owners.enumerated().map { index, owner in
      observation(bundle: owner, x: 1004 + Double(index) * 37, y: 6.5, width: 36,
        isOnscreen: true, window: UInt32(10 + index), pid: Int32(100 + index))
    })
    var split = [RawSourceItemObservation]()
    for item in before {
      let old = item.observation
      let owner = try #require(old.bundleIdentifier)
      let x = try #require(old.frame?.x)
      split.append(observation(bundle: owner, x: x, y: 7.5, width: 36, role: "UnverifiedStatusWindow",
        isOnscreen: true, window: old.statusWindowIdentifier, pid: old.processIdentifier))
      split.append(observation(bundle: owner, x: x + 48, y: 6.5, width: 36, pid: old.processIdentifier))
    }
    func validate(_ items: [ClassifiedSourceItem], previous: [ClassifiedSourceItem]) throws {
      try NativeMenuBarController.validateConcealment(items, allowedKeys: keys, boundary: divider,
        safeFrame: safe, previousItems: previous)
    }
    let shifted = assessor.classify(split)
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      try validate(shifted, previous: before)
    }
    try validate(before, previous: before)
    // A repeat without an intervening verified binding, a new window, or an
    // independent protected obstacle must still stop automatic recovery.
    let extra = observation(bundle: "com.apple.fixed", x: 970, y: 6.5, isOnscreen: true, window: 99, pid: 200)
    var changed = split
    changed[0] = observation(bundle: owners[0], x: 1004, y: 7.5, width: 36, role: "UnverifiedStatusWindow",
      isOnscreen: true, window: 99, pid: 100)
    for (items, previous) in [(shifted, shifted), (assessor.classify(changed), before),
      (assessor.classify(split + [extra]), before)] {
      do {
        try validate(items, previous: previous)
        Issue.record("An unverified obstacle cannot authorize hiding")
      } catch {
        #expect(NativeMenuBarController.diagnosticReason(error) == .unsafeConcealment)
      }
    }
  }

  @Test("A confirmed unsafe item stops final concealment even beside unknown geometry",
    arguments: [false, true])
  func finalConcealmentPrioritizesConfirmedSafety(unknownFirst: Bool) throws {
    let unknown = observation(bundle: "example.hidden", x: 1220)
    let unsafe = observation(bundle: "com.apple.protected", x: 1190)
    let items = IdentityAssessor().classify(unknownFirst ? [unknown, unsafe] : [unsafe, unknown])
    do {
      try NativeMenuBarController.validateConcealment(items, allowedKeys: ["example.hidden"],
        boundary: boundary, safeFrame: safeFrame)
      Issue.record("A protected source must prevent concealment")
    } catch {
      #expect(NativeMenuBarController.diagnosticReason(error) == .unsafeConcealment)
      #expect(!NativeMenuBarController.shouldRetrySelectedReturn(after: error))
    }
  }

  @Test("A concealment baseline incorporates a verified offscreen mirror",
    arguments: [false, true])
  func concealmentBaselineChecksMirror(mirrorRemainsVisible: Bool) {
    let primary = statusWindow(id: 10, pid: 100)
    let mirror = statusWindow(id: 11, pid: 100, y: 1600)
    let other = statusWindow(id: 20, pid: 200)
    let before = [primary, mirror, other]
    let after = [statusWindow(id: 10, pid: 100, visible: false),
      statusWindow(id: 11, pid: 100, y: 1600, visible: mirrorRemainsVisible), other]
    let items = IdentityAssessor().classify([
      observation(bundle: "example.hidden", x: primary.frame.x, window: 10),
      observation(bundle: "example.shown", x: other.frame.x, window: 20, pid: 200),
    ])

    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before, after: after,
      items: items, concealedSources: ["example.hidden": 100]) == (mirrorRemainsVisible ? nil : after))
  }

  @Test("Losing a measured row cannot clear an onscreen mirror reported as a protected window",
    arguments: [false, true])
  func alignedMirrorLosesRow(stalePrimaryFlag: Bool) throws {
    let owner = "example.hidden"
    let divider = ItemFrame(x: -790, y: 0, width: 1922, height: 24)
    let other = ItemFrame(x: 1728, y: 0, width: 1920, height: 24)
    let source = observation(bundle: owner, x: -1020, isOnscreen: stalePrimaryFlag, window: 10)
    let primary = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: try #require(source.frame), isOnscreen: stalePrimaryFlag)
    let frame = ItemFrame(x: 1830, y: 0, width: 24, height: 24)
    let expected = NativeMenuBarController.StatusWindowBinding(id: 11, pid: 100, bundle: owner)
    var previous = Set<NativeMenuBarController.StatusWindowBinding>()
    for row in [other, nil, nil, other] {
      // Both displays start at y=0. The scanner includes the unbound copy
      // alongside the sole AX item, even while the primary is offscreen.
      let copy = StatusWindowState(processIdentifier: 100, windowIdentifier: 11,
        frame: frame, isOnscreen: true, menuBarRow: row)
      let fallback = try #require(unrepresentedStatusWindows([copy], comparedTo: [source]).first)
      let items = IdentityAssessor().classify([source, observation(bundle: owner, x: fallback.frame.x,
        role: "UnverifiedStatusWindow", isOnscreen: true, window: fallback.windowIdentifier)])
      #expect(items.contains { $0.identity.persistentKey == nil && $0.manageability == .protected })
      let windows = [primary, StatusWindowState(processIdentifier: 100, windowIdentifier: 11,
        frame: frame, isOnscreen: true, menuBarRow: row)]
      let fresh = NativeMenuBarController.visibleHiddenMirrors(items: items, hidden: [owner],
        windows: windows, boundary: divider)
      #expect(fresh == (row == nil ? [] : [expected]))
      previous = NativeMenuBarController.visibleHiddenMirrors(items: items, hidden: [owner],
        windows: windows, boundary: divider, previous: previous)
      #expect(previous == [expected])
      #expect(NativeMenuBarController.visibleHiddenMirrors(items: items, hidden: [owner],
        windows: nil, boundary: divider, previous: previous) == [expected])
      // If AX starts addressing the copy itself, it is no longer a mirror.
      let active = IdentityAssessor().classify([observation(bundle: owner, x: frame.x, isOnscreen: true, window: 11)])
      #expect(NativeMenuBarController.visibleHiddenMirrors(items: active, hidden: [owner],
        windows: windows, boundary: divider, previous: previous).isEmpty)
    }
  }

  @Test("A mixed-placement owner cannot certify an unbound visible mirror")
  func concealmentBaselineRejectsMixedOwnerMirror() {
    let hidden = statusWindow(id: 10, pid: 100)
    let shown = statusWindow(id: 11, pid: 100)
    let unresolvedMirror = statusWindow(id: 12, pid: 100, y: 1600)
    let before = [hidden, shown, unresolvedMirror]
    let moved = statusWindow(id: 10, pid: 100, visible: false)
    let items = IdentityAssessor().classify([
      observation(bundle: "example.mixed", x: hidden.frame.x, window: 10, identifier: "hidden"),
      observation(bundle: "example.mixed", x: shown.frame.x, window: 11, identifier: "shown"),
    ])
    let concealedSources = ["example.mixed#ax:hidden": Int32(100)]

    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: [hidden, shown],
      after: [moved, shown], items: items, concealedSources: concealedSources) == [moved, shown])
    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before,
      after: [moved, shown, unresolvedMirror], items: items, concealedSources: concealedSources) == nil)
    #expect(NativeMenuBarController.verifiedConcealmentBaseline(before: before,
      after: [moved, shown, statusWindow(id: 12, pid: 100, y: 1600, visible: false)],
      items: items, concealedSources: concealedSources) == nil)
  }

  @Test("Fixture concealment needs every native mirror clear of all displays")
  func fixtureMirrorsAreOffscreen() {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let wide = CGRect(x: 1728, y: -356, width: 1920, height: 1080)
    let source = observation(bundle: "example.fixture", x: 763, y: -356, width: 26,
      isOnscreen: false, window: 10)
    let primary = StatusWindowState(processIdentifier: 100, windowIdentifier: 11,
      frame: ItemFrame(x: -1162, y: 0, width: 40, height: 37), isOnscreen: false)
    let mirror = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: 756, y: -356, width: 40, height: 24), isOnscreen: false)
    #expect(fixtureIsOffscreen(source, windows: [primary, mirror], displays: [wide, main]))
    let visible = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: mirror.frame, isOnscreen: true)
    let extra = StatusWindowState(processIdentifier: 100, windowIdentifier: 12,
      frame: mirror.frame, isOnscreen: false)
    for windows in [[mirror], [primary, primary], [mirror, mirror], [primary, mirror, extra],
      [primary, visible], [primary, extra]] {
      #expect(!fixtureIsOffscreen(source, windows: windows, displays: [main, wide]))
    }
    // Both windows are left of their own row, but one now overlaps the other screen.
    let aligned = observation(bundle: "example.fixture", x: 763, width: 26, isOnscreen: false, window: 10)
    let overlapping = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: 756, y: 0, width: 40, height: 24), isOnscreen: false)
    #expect(!fixtureIsOffscreen(aligned, windows: [primary, overlapping],
      displays: [main, wide.offsetBy(dx: 0, dy: 356)]))
  }

  private func statusWindow(id: UInt32, pid: Int32, y: Double = 0, visible: Bool = true) -> StatusWindowState {
    StatusWindowState(processIdentifier: pid, windowIdentifier: id,
      frame: ItemFrame(x: visible ? 1000 + Double(id) * 32 : -200, y: y, width: 24, height: 24),
      isOnscreen: visible)
  }

  private func observation(bundle: String, x: Double, y: Double = 0, width: Double = 24,
    role: String = "AXMenuBarItem",
    isOnscreen: Bool? = nil, window: UInt32? = nil, identifier: String? = nil,
    pid: Int32 = 100) -> RawSourceItemObservation {
    RawSourceItemObservation(
      runtimeID: "fixture:\(x)", processIdentifier: pid, bundleIdentifier: bundle,
      applicationName: "Fixture", role: role,
      frame: ItemFrame(x: x, y: y, width: width, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(identifierCandidate: identifier), observedOrder: 0, isOnscreen: isOnscreen,
      statusWindowIdentifier: window)
  }
}
