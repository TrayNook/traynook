import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Concealed inventory monitoring")
@MainActor
struct AppModelInventoryTests {
  private let known: Set<String> = ["example.timer", "example.known", "example.bar"]
  private let hidden: Set<String> = ["example.timer", "example.known"]

  private func reveals(_ changes: [AppModel.KeyedChange], known: Set<String>? = nil,
    hidden: Set<String>? = nil, visible: Set<String> = []) -> Bool {
    changes.contains {
      $0.requiresReveal(known: known ?? self.known, hidden: hidden ?? self.hidden, verifiedVisible: visible)
    }
  }

  @Test("An unchanged multi-item system app does not reopen the hidden section")
  func stableSystemItemsRemainConcealed() {
    let inventory = IdentityAssessor().classify([
      item(),
      item(bundle: "com.apple.controlcenter", pid: 20, index: 0, identifier: "clock", window: 1),
      item(bundle: "com.apple.controlcenter", pid: 20, index: 1, identifier: "wifi", window: 2),
    ])
    #expect(!reveals(AppModel.keyedChanges(from: inventory, to: inventory)))
  }

  @Test("Dynamic titles, geometry, and ordering do not change source identity")
  func metadataChangesRemainConcealed() {
    let before = IdentityAssessor().classify([item(identifier: "primary", window: 1)])
    let after = IdentityAssessor().classify([
      item(index: 2, identifier: "primary", title: "updated", x: -300, window: 1),
    ])
    #expect(!reveals(AppModel.keyedChanges(from: before, to: after)))
  }

  @Test("A restarted or relaunched hidden source rebinds its process instead of revealing")
  func hiddenSourcesRebind() {
    let assessor = IdentityAssessor()
    let original = assessor.classify([item(identifier: "primary")])
    let restartChanges = AppModel.keyedChanges(from: original, to: assessor.classify([item(pid: 30, identifier: "primary")]))
    #expect(!reveals(restartChanges))
    #expect(restartChanges.contains { AppModel.rebindsProcess($0, hidden: hidden) })

    let relaunchChanges = AppModel.keyedChanges(from: [], to: assessor.classify([item(bundle: "example.known", pid: 31)]))
    #expect(!reveals(relaunchChanges))
    #expect(relaunchChanges.contains { AppModel.rebindsProcess($0, hidden: hidden) })
    #expect(!relaunchChanges.contains { AppModel.rebindsProcess($0, hidden: []) })

    #expect(!reveals(AppModel.keyedChanges(from: original, to: [])))
  }

  @Test("A Menu Bar source that restarts or relaunches is never trusted as hidden")
  func menuBarSourcesAreNotTrusted() {
    let assessor = IdentityAssessor()
    let before = assessor.classify([item(bundle: "example.bar", pid: 50)])
    let restarted = AppModel.keyedChanges(from: before, to: assessor.classify([item(bundle: "example.bar", pid: 51)]))
    #expect(!restarted.contains { AppModel.rebindsProcess($0, hidden: hidden) })
    #expect(reveals(restarted))
    #expect(!AppModel.inventoryRequiresReview(restarted, hidden: hidden))
    #expect(!reveals(restarted, visible: ["example.bar"]))

    let relaunched = AppModel.keyedChanges(from: [], to: assessor.classify([item(bundle: "example.bar", pid: 52)]))
    #expect(!relaunched.contains { AppModel.rebindsProcess($0, hidden: hidden) })
    #expect(reveals(relaunched))
    #expect(!AppModel.inventoryRequiresReview(relaunched, hidden: hidden))
    #expect(!reveals(relaunched, visible: ["example.bar"]))
  }

  @Test("An unverified new source or ambiguity affecting a hidden item requests a reveal")
  func realInventoryChangesReveal() {
    let assessor = IdentityAssessor()
    let original = assessor.classify([item(identifier: "primary")])
    let newSource = AppModel.keyedChanges(from: original,
      to: assessor.classify([item(identifier: "primary"), item(bundle: "example.new", pid: 30)]))
    #expect(reveals(newSource))
    #expect(!AppModel.inventoryRequiresReview(newSource, hidden: hidden))
    let ambiguous = AppModel.keyedChanges(
      from: assessor.classify([item(index: 0), item(index: 1)]),
      to: assessor.classify([item(index: 0), item(index: 1), item(index: 2)]))
    #expect(reveals(ambiguous))
    #expect(AppModel.inventoryRequiresReview(ambiguous, hidden: hidden))
  }

  @Test("A new stable source already verified visible does not reopen hidden items")
  func visibleNewSourceKeepsConcealment() {
    let assessor = IdentityAssessor()
    let changes = AppModel.keyedChanges(from: assessor.classify([item()]),
      to: assessor.classify([item(), item(bundle: "example.new", pid: 30)]))
    #expect(!reveals(changes, visible: ["example.new"]))
    #expect(reveals(changes))
  }

  @Test("Ambiguity in a Menu Bar-only app cannot transfer a hidden placement",
    arguments: ["com.apple.controlcenter", "example.bar"])
  func ambiguousVisibleGroup(_ owner: String) throws {
    let assessor = IdentityAssessor()
    let first = item(bundle: owner, pid: 40, index: 0, identifier: "primary", window: 10)
    let second = item(bundle: owner, pid: 40, index: 1, identifier: "other", window: 11)
    let stable = assessor.classify([first, second])
    let transient = assessor.classify([first, second, item(bundle: owner, pid: 40, index: 2)])
    for (before, after) in [(stable, transient), (transient, stable)] {
      let changes = AppModel.keyedChanges(from: before, to: after)
      try #require(changes.map(\.change.kind) == [.ambiguousInventoryChanged])
      #expect(changes.first?.key == nil)
      #expect(!reveals(changes))
      let returned = AppModel.keyedChanges(from: [], to: assessor.classify([item(window: 42)]))
      #expect(AppModel.returnedHiddenKeys(changes + returned, hidden: hidden) == ["example.timer"])
      #expect(!reveals(changes, hidden: ["\(owner).other#w0"]))
      for key in [owner, "\(owner)#w0", "\(owner)#ax:primary"] {
        #expect(reveals(changes, hidden: [key]))
      }
    }
  }

  @Test("A transient ranked system indicator can disappear without changing a hidden assignment")
  func protectedIndicatorRemoval() {
    let owner = "com.apple.controlcenter"
    let assessor = IdentityAssessor()
    let clock = item(bundle: owner, pid: 40, index: 0, identifier: "clock", window: 10)
    let indicator = item(bundle: owner, pid: 40, index: 1, window: 11)
    let changes = AppModel.keyedChanges(from: assessor.classify([clock, indicator]), to: assessor.classify([clock]))
    #expect(changes.contains { $0.isRankedSibling && $0.change.kind == .removed })
    #expect(!reveals(changes))
  }

  @Test("An unattributed owner cannot be assumed unrelated to hidden items")
  func unattributedGroupStillRequiresReview() {
    let item = RawSourceItemObservation(runtimeID: "40:0", processIdentifier: 40, bundleIdentifier: nil,
      applicationName: nil, role: "AXMenuBarItem", frame: nil, actions: [],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    let changes = AppModel.keyedChanges(from: [], to: IdentityAssessor().classify([item]))
    #expect(reveals(changes))
    #expect(AppModel.inventoryRequiresReview(changes, hidden: hidden))
  }

  @Test("Slow discovery needs a nonempty unchanged native baseline with no unsafe geometry")
  func slowDiscoveryRequiresUnchangedNativeSources() {
    let hidden = StatusWindowState(processIdentifier: 10, windowIdentifier: 1,
      frame: ItemFrame(x: -100, y: 0, width: 24, height: 37), isOnscreen: false)
    let visible = StatusWindowState(processIdentifier: 20, windowIdentifier: 2,
      frame: ItemFrame(x: 1300, y: 0, width: 24, height: 37), isOnscreen: true)
    let baseline = [hidden, visible]
    #expect(AppModel.canRetainConcealment(lastVerified: baseline, current: baseline, unsafeScans: 0))
    for current: [StatusWindowState]? in [nil, [], [hidden], baseline + [visible],
      [hidden, StatusWindowState(processIdentifier: 21, windowIdentifier: visible.windowIdentifier,
        frame: visible.frame, isOnscreen: true)],
      [StatusWindowState(processIdentifier: 10, windowIdentifier: 1,
        frame: ItemFrame(x: -200, y: 0, width: 24, height: 37), isOnscreen: false), visible],
      [StatusWindowState(processIdentifier: 10, windowIdentifier: 1,
        frame: hidden.frame, isOnscreen: true), visible]] {
      #expect(!AppModel.canRetainConcealment(lastVerified: baseline, current: current, unsafeScans: 0))
    }
    #expect(!AppModel.canRetainConcealment(lastVerified: [], current: [], unsafeScans: 0))
    #expect(!AppModel.canRetainConcealment(lastVerified: nil, current: baseline, unsafeScans: 0))
    #expect(!AppModel.canRetainConcealment(lastVerified: baseline, current: baseline, unsafeScans: 1))
  }

  @Test("Full-window refusal distinguishes ownership, visibility and geometry without relaxing equality")
  func concealmentRefusalDetail() {
    func source(pid: Int32 = 10, id: UInt32 = 1, visible: Bool = true, x: Double = 900,
      row: ItemFrame? = nil) -> StatusWindowState {
      StatusWindowState(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: x, y: 0, width: 24, height: 24), isOnscreen: visible, menuBarRow: row)
    }
    let original = source()
    let changes: [(StatusWindowState, DiagnosticHistory.ConcealmentRefusal)] = [
      (source(pid: 0), .invalidSources), (source(id: 2), .windowSetChanged),
      (source(pid: 11), .ownerChanged), (source(visible: false), .visibilityChanged),
      (source(x: 901), .geometryChanged),
      (source(row: ItemFrame(x: 0, y: 0, width: 1500, height: 24)), .geometryChanged),
    ]
    for (changed, reason) in changes {
      #expect(AppModel.concealmentRefusal(lastVerified: [original], current: [changed], unsafeScans: 0) == reason)
    }
    #expect(AppModel.concealmentRefusal(lastVerified: [original], current: nil, unsafeScans: 1) == .unsafeGeometry)
  }

  @Test("Only one bound offscreen Control Center window may shift one point during discovery failure")
  func controlCenterShiftRequiresStablePeers() {
    func source(_ bundle: String, _ id: UInt32 = 10) -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100,
        bundleIdentifier: bundle, applicationName: nil, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1350, y: 0, width: 32, height: 24), actions: [],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: false,
        statusWindowIdentifier: id)])[0]
    }
    func window(_ x: Double, id: UInt32 = 10, pid: Int32 = 100, y: Double = 0,
      visible: Bool = false) -> StatusWindowState {
      StatusWindowState(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: x, y: y, width: 32, height: 24), isOnscreen: visible)
    }
    let control = source("com.apple.controlcenter")
    let peer = window(-1000, id: 20, pid: 200)
    func refusal(_ windows: [StatusWindowState], sources: [ClassifiedSourceItem]) -> DiagnosticHistory.ConcealmentRefusal? {
      AppModel.concealmentRefusal(lastVerified: [window(1350), peer], current: windows,
        unsafeScans: 0, sources: sources)
    }
    let shifted = [window(1351), peer]
    #expect(refusal(shifted, sources: [control]) == nil)
    #expect(refusal(shifted, sources: [source("example.timer")]) == .geometryChanged)
    #expect(refusal(shifted, sources: [source("com.apple.controlcenter", 11)]) == .geometryChanged)
    #expect(refusal(shifted, sources: [control, control]) == .geometryChanged)
    #expect(refusal([window(1352), peer], sources: [control]) == .geometryChanged)
    #expect(refusal([window(1350, y: 1), peer], sources: [control]) == .geometryChanged)
    #expect(refusal([window(1351, visible: true), peer], sources: [control]) == .visibilityChanged)
    #expect(refusal([window(1351), window(1100, id: 20, pid: 200, visible: true)],
      sources: [control]) == .visibilityChanged)
    #expect(refusal([window(1351), window(-1000, id: 20, pid: 201)], sources: [control]) == .ownerChanged)
  }

  @Test("Only lifecycle returns of saved hidden identities qualify for a placement check")
  func returnedHiddenSourcesNeedPlacementRepair() {
    let assessor = IdentityAssessor()
    let original = assessor.classify([item(identifier: "primary", window: 10)])
    let returned = assessor.classify([item(pid: 30, identifier: "primary", x: 1300, window: 20)])
    let restart = AppModel.keyedChanges(from: original, to: returned)
    #expect(AppModel.returnedHiddenKeys(restart, hidden: hidden) == ["example.timer"])
    #expect(AppModel.returnedHiddenKeys(restart, hidden: []) == [])

    let reappeared = AppModel.keyedChanges(from: [], to: assessor.classify([item(bundle: "example.known", pid: 31)]))
    #expect(AppModel.returnedHiddenKeys(reappeared, hidden: hidden) == ["example.known"])
    let drag = AppModel.keyedChanges(from: returned,
      to: assessor.classify([item(pid: 30, identifier: "primary", x: 1400, window: 20)]))
    #expect(AppModel.returnedHiddenKeys(drag, hidden: hidden) == [])
    let recreated = AppModel.keyedChanges(from: original,
      to: assessor.classify([item(identifier: "primary", x: 1300, window: 21)]))
    #expect(AppModel.returnedHiddenKeys(recreated, hidden: hidden) == ["example.timer"])
  }

  @Test("Individual lifecycle repair requires an onscreen bound native window")
  func repairRequiresPositiveNativeVisibility() throws {
    func source(visible: Bool?, window: UInt32?) throws -> ClassifiedSourceItem {
      try #require(IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "10:0",
        processIdentifier: 10, bundleIdentifier: "example.timer", applicationName: "Fixture",
        role: "AXMenuBarItem", frame: ItemFrame(x: 1300, y: 0, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0,
        isOnscreen: visible, statusWindowIdentifier: window)]).first)
    }
    let inspection = NativeMenuBarController.Inspection(setupMessage: nil,
      items: ["10:0": .init(behindBoundary: false, isClipped: false, isVerifiedVisible: true)])
    for visibility: Bool? in [nil, false, true] {
      for window: UInt32? in [nil, 20] {
        let keys = AppModel.verifiedVisibleSourceKeys([try source(visible: visibility, window: window)],
          inspection: inspection)
        #expect(keys == (visibility == true && window != nil ? ["example.timer"] : []))
      }
    }
  }

  @Test("Returned-source repair is paced, bounded, and bound to the observed native identity")
  func repairAttemptsAreBounded() throws {
    let assessor = IdentityAssessor()
    let source = try #require(assessor.classify([item(window: 10)]).first)
    var repair = AppModel.HiddenSourceRepair(source: source)
    let now = Date(timeIntervalSince1970: 100)
    let first = repair.takeAttempt(now: now)
    let early = repair.takeAttempt(now: now.addingTimeInterval(2.9))
    let second = repair.takeAttempt(now: now.addingTimeInterval(3))
    let third = repair.takeAttempt(now: now.addingTimeInterval(6))
    let exhausted = repair.takeAttempt(now: now.addingTimeInterval(60))
    #expect(first)
    #expect(!early)
    #expect(second)
    #expect(third)
    #expect(!exhausted)
    #expect(repair.attempts == 3)
    #expect(repair.matches(source))
    #expect(!repair.matches(try #require(assessor.classify([item(pid: 20, window: 10)]).first)))
    #expect(!repair.matches(try #require(assessor.classify([item(window: 11)]).first)))
    var exhaustedRepair: AppModel.HiddenSourceRepair? = repair
    let automatic = AppModel.takePlacementAttempt(automatic: true, repair: &exhaustedRepair, source: source,
      now: now.addingTimeInterval(60))
    let manual = AppModel.takePlacementAttempt(automatic: false, repair: &exhaustedRepair, source: source,
      now: now.addingTimeInterval(60))
    #expect(!automatic)
    #expect(manual, "Explicit Retry is independent of the automatic repair budget.")
    #expect(exhaustedRepair?.attempts == 3)
  }

  @Test("A refused returned source cannot consume a later source's repair budget or block its move")
  func returnedSourceFailuresAreIsolated() async throws {
    let assessor = IdentityAssessor()
    let refusing = try #require(assessor.classify([item(bundle: "example.refusing", window: 10)]).first)
    let working = try #require(assessor.classify([item(bundle: "example.working", pid: 20, window: 20)]).first)
    let sources = ["example.refusing": refusing, "example.working": working]
    var repairs = sources.mapValues { AppModel.HiddenSourceRepair(source: $0) }
    let now = Date(timeIntervalSince1970: 100)
    let queued = sources.keys.filter { repairs[$0]?.canAttempt(now: now) == true }
    #expect(queued.count == 2)
    #expect(repairs.values.allSatisfy { $0.attempts == 0 }, "Queueing is not a native move attempt.")
    let placements = [SavedItem(id: "example.refusing", placement: .dropdown),
      SavedItem(id: "example.working", placement: .alwaysHidden)]
    var calls: [String] = []
    var validations = 0
    let warnings = try await AppModel.applyIndividualPlacementsWithFallback(placements, move: { saved in
      let source = try #require(sources[saved.id])
      let dispatched = AppModel.takePlacementAttempt(automatic: true, repair: &repairs[saved.id],
        source: source, now: now)
      guard dispatched else { return false }
      calls.append(saved.id)
      if saved.id == "example.refusing" { throw AppError.message("App refused movement") }
      return true
    }, refresh: { validations += 1 }, verifyConcealed: {}, reorder: {})
    #expect(calls == placements.map(\.id))
    #expect(repairs["example.refusing"]?.attempts == 1)
    #expect(repairs["example.working"]?.attempts == 1)
    #expect(validations > 0)
    #expect(warnings == ["App refused movement"])
  }

  @Test("Temporary input and inventory failures defer automatic repairs without exhausting refusals",
    arguments: [NativeMenuActionError.inputNotIdle, .inputInterrupted, .placementInterrupted, .inventoryUnavailable])
  func transientRepairsRemainEligible(_ error: NativeMenuActionError) throws {
    let source = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    var repair: AppModel.HiddenSourceRepair? = AppModel.HiddenSourceRepair(source: source)
    let now = Date(timeIntervalSince1970: 100)
    for attempt in 0..<5 {
      let dispatched = AppModel.takePlacementAttempt(automatic: true, repair: &repair, source: source,
        now: now.addingTimeInterval(Double(attempt * 3)))
      #expect(dispatched)
      let deferred = AppModel.deferAutomaticPlacementFailure(error, repair: &repair)
      #expect(deferred)
      #expect(repair?.attempts == 0)
      #expect(repair?.canAttempt(now: now.addingTimeInterval(Double(attempt * 3) + 1)) == false,
        "A transient refund must retain the three-second pause.")
    }
    let healthy = AppModel.takePlacementAttempt(automatic: true, repair: &repair, source: source,
      now: now.addingTimeInterval(15))
    #expect(healthy)
    let refused = AppModel.deferAutomaticPlacementFailure(AppError.message("App refused movement"), repair: &repair)
    #expect(!refused)
    #expect(repair?.attempts == 1)
  }

  @Test("Ambiguous identity blocks recovery even alongside a returning Menu Bar source")
  func ambiguityWinsOverRecoverableChanges() {
    let assessor = IdentityAssessor()
    let returning = AppModel.keyedChanges(from: [],
      to: assessor.classify([item(bundle: "example.bar", pid: 50)]))
    let ambiguous = AppModel.keyedChanges(
      from: assessor.classify([item(index: 0), item(index: 1)]),
      to: assessor.classify([item(index: 0), item(index: 1), item(index: 2)]))

    for changes in [returning + ambiguous, ambiguous + returning] {
      #expect(reveals(changes))
      #expect(AppModel.inventoryRequiresReview(changes, hidden: hidden))
    }
  }

  @Test("Only owners with a hidden placement need a review when visible sibling identities change",
    arguments: [false, true])
  func visibleSiblingChanges(usesIdentifiers: Bool) {
    let owner = "example.pair"
    let assessor = IdentityAssessor()
    func source(_ index: Int, _ window: UInt32) -> RawSourceItemObservation {
      item(bundle: owner, pid: 40, index: index,
        identifier: usesIdentifiers ? "id\(index)" : nil, window: window)
    }
    let pair = assessor.classify([source(0, 10), source(1, 11)])
    let single = assessor.classify([source(0, 10)])
    let recreated = assessor.classify([source(0, 10), source(1, 12)])
    let pairKeys = Set(pair.compactMap(\.identity.persistentKey))
    for (before, after) in [(pair, single), (pair, recreated), (pair, []), (single, pair)] {
      let changes = AppModel.keyedChanges(from: before, to: after)
      let visible = Set(after.compactMap(\.identity.persistentKey))
      #expect(!reveals(changes, known: [owner], hidden: ["example.other"], visible: visible))
      #expect(!AppModel.inventoryRequiresReview(changes, hidden: ["\(owner).other#w0"]))
    }
    let removal = AppModel.keyedChanges(from: pair, to: single)
    for key in [owner, "\(owner)#ax:offline", "\(owner)#w1"] {
      #expect(AppModel.inventoryRequiresReview(removal, hidden: [key]))
    }
    let addition = AppModel.keyedChanges(from: single, to: pair)
    #expect(reveals(addition, known: [owner], hidden: [], visible: []))
    #expect(reveals(addition, known: [owner], hidden: [owner], visible: pairKeys))
  }

  @Test("Ranked siblings with hidden assignments reveal whenever their set or windows change")
  func rankedSiblingsRevealOnShift() {
    let assessor = IdentityAssessor()
    let pair = assessor.classify([
      item(bundle: "example.pair", pid: 40, index: 0, window: 10),
      item(bundle: "example.pair", pid: 40, index: 1, window: 11),
    ])
    let pairKeys: Set<String> = ["example.pair#w0", "example.pair#w1"]
    let appearing = AppModel.keyedChanges(from: [], to: pair)
    #expect(Set(appearing.compactMap(\.key)) == pairKeys)
    #expect(reveals(appearing, known: pairKeys, hidden: [], visible: pairKeys) == false)
    #expect(!reveals(appearing, known: ["example.pair#w0"], hidden: [], visible: pairKeys))
    #expect(reveals(appearing, known: ["example.pair#w0"], hidden: ["example.pair#w0"], visible: pairKeys))
    #expect(appearing.allSatisfy { AppModel.rebindsProcess($0, hidden: pairKeys) })

    // One sibling goes away: the survivor would silently take rank 0.
    let survivor = assessor.classify([item(bundle: "example.pair", pid: 40, index: 1, window: 11)])
    let removal = AppModel.keyedChanges(from: pair, to: survivor)
    #expect(reveals(removal, known: pairKeys.union(["example.pair"]), hidden: pairKeys, visible: []))
    #expect(AppModel.inventoryRequiresReview(removal, hidden: pairKeys))

    // A sibling is recreated with a newer window: ranks swap with no created/removed change.
    let recreated = assessor.classify([
      item(bundle: "example.pair", pid: 40, index: 0, window: 12),
      item(bundle: "example.pair", pid: 40, index: 1, window: 11),
    ])
    let swap = AppModel.keyedChanges(from: pair, to: recreated)
    #expect(swap.contains { $0.windowReplaced })
    #expect(reveals(swap, known: pairKeys, hidden: pairKeys, visible: []))
    #expect(AppModel.inventoryRequiresReview(swap, hidden: pairKeys))
    #expect(!swap.contains { AppModel.rebindsProcess($0, hidden: pairKeys) })

    // From one item to two: the plain key disappears and two unknown keys appear.
    let single = assessor.classify([item(bundle: "example.pair", pid: 40, index: 0, window: 10)])
    let growth = AppModel.keyedChanges(from: single, to: pair)
    #expect(reveals(growth, known: ["example.pair"], hidden: ["example.pair"], visible: []))
  }

  @Test("Only a confirmed application exit can retire all hidden sibling ranks without review",
    arguments: ["quit", "stillRunning", "window", "partial", "pending", "noNativeRow", "newProcess"])
  func rankedOwnerExit(_ scenario: String) {
    let owner = "example.pair"
    let pair = IdentityAssessor().classify([
      item(bundle: owner, pid: 40, index: 0, window: 10),
      item(bundle: owner, pid: 40, index: 1, window: 11),
    ])
    let keys = Set(pair.compactMap(\.identity.persistentKey))
    let current = IdentityAssessor().classify(scenario == "partial" || scenario == "newProcess"
      ? [item(bundle: owner, pid: scenario == "partial" ? 40 : 41, window: 11)] : [])
    let window = StatusWindowState(processIdentifier: scenario == "window" ? 40 : 88,
      windowIdentifier: 11, frame: ItemFrame(x: 1300, y: 0, width: 24, height: 24), isOnscreen: true)
    var prepared = AppModel.PreparedInventory(observed: current,
      statusWindows: scenario == "noNativeRow" ? nil : [window],
      changes: AppModel.keyedChanges(from: pair, to: current), known: keys, hidden: keys)
    #expect(AppModel.inventoryRequiresReview(prepared.changes, hidden: keys))
    prepared.excludeTerminatedRanks(previous: pair, pending: scenario == "pending" ? keys : []) {
      $0 == 40 && $1 == owner && scenario != "stillRunning"
    }
    #expect(AppModel.inventoryRequiresReview(prepared.changes, hidden: keys) == (scenario != "quit"))
  }

  @Test("An identifier-keyed sibling leaving reveals, since the survivor is re-keyed")
  func identifierSiblingRemovalReveals() {
    let assessor = IdentityAssessor()
    let pair = assessor.classify([
      item(bundle: "example.pair", pid: 40, index: 0, identifier: "foo", window: 10),
      item(bundle: "example.pair", pid: 40, index: 1, identifier: "bar", window: 11),
    ])
    let keys: Set<String> = ["example.pair#ax:foo", "example.pair#ax:bar"]
    let survivor = assessor.classify([item(bundle: "example.pair", pid: 40, index: 0, identifier: "foo", window: 10)])
    #expect(survivor[0].identity.persistentKey == "example.pair")
    let removal = AppModel.keyedChanges(from: pair, to: survivor)
    #expect(reveals(removal, known: keys, hidden: keys, visible: []))
    #expect(AppModel.inventoryRequiresReview(removal, hidden: keys))

    // A transient system sibling (Control Centre's camera indicator) leaving a
    // larger group changes no other key and must not reopen the section.
    let trio = assessor.classify([
      item(bundle: "com.apple.controlcenter", pid: 41, index: 0, identifier: "clock", window: 20),
      item(bundle: "com.apple.controlcenter", pid: 41, index: 1, identifier: "wifi", window: 21),
      item(bundle: "com.apple.controlcenter", pid: 41, index: 2, identifier: "audiovideo", window: 22),
    ])
    let duo = assessor.classify([
      item(bundle: "com.apple.controlcenter", pid: 41, index: 0, identifier: "clock", window: 20),
      item(bundle: "com.apple.controlcenter", pid: 41, index: 1, identifier: "wifi", window: 21),
    ])
    let systemKeys = Set(trio.compactMap(\.identity.persistentKey))
    #expect(!reveals(AppModel.keyedChanges(from: trio, to: duo), known: systemKeys, hidden: [], visible: []))
    #expect(!reveals(AppModel.keyedChanges(from: duo, to: trio), known: systemKeys, hidden: [], visible: systemKeys))
    // Even unknown and not yet verified visible: a system item cannot be hidden by us.
    #expect(!reveals(AppModel.keyedChanges(from: duo, to: trio), known: [], hidden: [], visible: []))
  }

  @Test("Replacing a ranked window without changing its rank still requires review")
  func rankedWindowReplacementWithoutMetadataChangesReveals() {
    let assessor = IdentityAssessor()
    let before = assessor.classify([
      item(bundle: "example.pair", pid: 40, index: 0, window: 10),
      item(bundle: "example.pair", pid: 40, index: 1, window: 11),
    ])
    let after = assessor.classify([
      item(bundle: "example.pair", pid: 40, index: 0, window: 10),
      item(bundle: "example.pair", pid: 40, index: 1, window: 12),
    ])
    let keys: Set<String> = ["example.pair#w0", "example.pair#w1"]
    let changes = AppModel.keyedChanges(from: before, to: after)

    #expect(changes.count == 1)
    #expect(changes.first?.key == "example.pair#w1")
    #expect(changes.first?.windowReplaced == true)
    #expect(AppModel.inventoryRequiresReview(changes, hidden: keys))
    #expect(reveals(changes, known: keys, hidden: keys, visible: []))
    #expect(!changes.contains { AppModel.rebindsProcess($0, hidden: keys) })
  }

  @Test("Runtime-only status windows never trigger a reveal by themselves")
  func unverifiedWindowsAreIgnored() {
    let assessor = IdentityAssessor()
    let before = assessor.classify([item(window: 1)])
    let panel = RawSourceItemObservation(runtimeID: "10:window:7", processIdentifier: 10,
      bundleIdentifier: "example.timer", applicationName: "Fixture", role: "UnverifiedStatusWindow",
      frame: ItemFrame(x: 1300, y: 0, width: 200, height: 24), actions: [],
      metadata: LiveAccessibilityMetadata(), observedOrder: 1, statusWindowIdentifier: 7)
    let changes = AppModel.keyedChanges(from: before, to: assessor.classify([item(window: 1), panel]))
    #expect(changes.contains { $0.change.kind == .created && $0.key == nil })
    #expect(!reveals(changes))
  }

  @Test("Saved keys reduce to their bundle identifier")
  func bundleOfKey() {
    #expect(AppModel.bundle(ofKey: "a.b") == "a.b")
    #expect(AppModel.bundle(ofKey: "a.b#w1") == "a.b")
    #expect(AppModel.bundle(ofKey: "a.b#ax:x#y") == "a.b")
    #expect(AppModel.bundle(ofKey: "#x") == "")
  }

  @Test("Live lookup follows inventory mutations and excludes duplicate or ambiguous identities",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func liveLookupTracksInventory() throws {
    NSApplication.shared.setActivationPolicy(.accessory)
    let defaults = UserDefaults.standard
    let preferenceKeys = ["TrayNookLauncher", "TrayNook.HiddenBoundary"].flatMap { name in
      ["NSStatusItem Preferred Position \(name)", "NSStatusItem Visible \(name)",
       "NSStatusItem VisibleCC \(name)"]
    }
    let previous = Dictionary(uniqueKeysWithValues: preferenceKeys.compactMap { key in
      defaults.object(forKey: key).map { (key, $0) }
    })
    let launcher = NSStatusBar.system.statusItem(withLength: 0)
    launcher.isVisible = false
    let native = NativeMenuBarController(launcher: launcher)
    defer {
      native.remove()
      NativeMenuBarController.removePreservingPosition(launcher)
      for key in preferenceKeys {
        if let value = previous[key] { defaults.set(value, forKey: key) }
        else { defaults.removeObject(forKey: key) }
      }
      defaults.synchronize()
    }
    let model = AppModel(native: native, store: nil)
    let assessor = IdentityAssessor()
    let original = try #require(assessor.classify([item(window: 1)]).first)
    let replacement = try #require(assessor.classify([item(pid: 20, window: 2)]).first)
    let key = try #require(original.identity.persistentKey)
    #expect(replacement.identity.persistentKey == key)

    model.items = [original]
    #expect(model.liveItem(key) == original)
    #expect(model.liveItem("example.unknown") == nil)
    model.items.append(replacement)
    #expect(model.liveItem(key) == nil)
    model.items.append(original)
    #expect(model.liveItem(key) == nil)
    model.items.removeLast()
    #expect(model.liveItem(key) == nil)
    model.items.removeLast()
    #expect(model.liveItem(key) == original)
    model.items[0] = replacement
    #expect(model.liveItem(key) == replacement)
    #expect(model.liveItem(key)?.observation.processIdentifier == 20)

    let ambiguous = assessor.classify([
      item(bundle: "example.ambiguous", pid: 30),
      item(bundle: "example.ambiguous", pid: 30, index: 1),
    ])
    #expect(ambiguous.allSatisfy { $0.identity.persistentKey == nil })
    model.items.append(contentsOf: ambiguous)
    #expect(model.liveItem("example.ambiguous") == nil)
    #expect(model.liveItem(key) == replacement)
    model.items.removeAll()
    #expect(model.liveItem(key) == nil)
  }

  private func item(bundle: String = "example.timer", pid: Int32 = 10,
    index: Int = 0, identifier: String? = nil, title: String = "ready", x: Double = 1100,
    window: UInt32? = nil
  ) -> RawSourceItemObservation {
    RawSourceItemObservation(runtimeID: "\(pid):\(index)", processIdentifier: pid,
      bundleIdentifier: bundle, applicationName: "Fixture", role: "AXMenuBarItem",
      frame: ItemFrame(x: x, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(identifierCandidate: identifier, title: title),
      observedOrder: index, statusWindowIdentifier: window)
  }
}
