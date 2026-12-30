import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Concealed inventory monitoring")
@MainActor
struct AppModelInventoryTests {
  private let known: Set<String> = ["example.timer", "example.known", "example.bar"]
  private let hidden: Set<String> = ["example.timer", "example.known"]

  @Test("A visible neighbour still sliding back after a menu closes needs a fresh inventory",
    arguments: ["firstReturn", "secondReturn", "external", "settled", "otherRow", "missingID",
      "offscreen", "noDivider", "misplaced", "newOwner", "protectedBehind", "missingInspection",
      "lostRow", "missingWindow", "wrongOwner", "ambiguous", "metadataTimeout", "movingControls",
      "returningHidden", "unexpectedlyVisible", "missingVisible"])
  func returningMenuNeighbour(_ event: String) {
    typealias Controller = NativeMenuBarController
    // Two consecutive handoffs moved the same neighbour 38 and 34 points.
    let external = event == "external"
    let y = external ? -1692.0 : 0.0
    let edge = external ? 1778.0 : 1200.0
    let width = event == "settled" ? 0.0 : event == "secondReturn" ? 34.0 : 38.0
    let divider = ItemFrame(x: edge - 3010, y: y + (external ? 0 : 7.5), width: 3010, height: 22)
    let row = ItemFrame(x: external ? -700 : 956, y: y - 1, width: external ? 3008 : 772,
      height: external ? 26 : 39)
    func peer(_ offset: Double, pid: Int32 = 11) -> RawSourceItemObservation {
      .init(runtimeID: "peer", processIdentifier: pid, bundleIdentifier: "example.bar", applicationName: nil,
        role: "AXMenuBarItem", frame: ItemFrame(x: edge + 7 - offset,
          y: event == "otherRow" ? -1692 : y + (external ? 0 : 6.5), width: 36, height: 24),
        actions: ["AXPress"], metadata: .init(), observedOrder: 1, isOnscreen: event != "offscreen",
        statusWindowIdentifier: event == "missingID" ? nil : 106)
    }
    let previous = IdentityAssessor().classify([item(window: 101), peer(0)])
    let neighbour = peer(width, pid: event == "newOwner" ? 12 : 11)
    var observed = IdentityAssessor().classify([item(window: 101), neighbour])
    if event == "protectedBehind" {
      observed[0] = .init(observation: observed[0].observation, identity: observed[0].identity,
        manageability: .protected)
    }
    let hiddenKeys = ["movingControls", "returningHidden", "unexpectedlyVisible"].contains(event)
      ? hidden.union(["example.bar"]) : hidden
    let sample = AppModel.PreparedInventory(observed: observed, statusWindows: nil,
      changes: AppModel.keyedChanges(from: previous, to: observed), known: known,
      hidden: event == "misplaced" ? [] : hiddenKeys)
    let side = Controller.observedHiddenSide(of: neighbour, boundary: divider, safeFrame: row, commandDrag: false)
    var states: [String: Controller.ItemInspection] = [
      "10:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
      "peer": .init(behindBoundary: side, isClipped: false, isVerifiedVisible: side == false),
    ]
    if event == "missingInspection" { states.removeValue(forKey: "peer") }
    if event == "lostRow" {
      states = states.mapValues { _ in .init(behindBoundary: nil, isClipped: false, isVerifiedVisible: false) }
    }
    let inspection = Controller.Inspection(setupMessage: nil, items: states,
      expandedBoundary: ["noDivider", "lostRow"].contains(event) ? nil : divider)
    let result: InventoryService.Inspection = switch event {
    case "missingWindow": .failure(.init(.windowMissing))
    case "wrongOwner": .failure(.init(.ownerChanged))
    case "ambiguous": .failure(.init(.windowAmbiguous))
    case "metadataTimeout": .failure(.init(.metadataUnavailable))
    case "movingControls": .failure(.init(.environmentChanged))
    case "returningHidden", "missingVisible":
      .failure(.init(visibilityChange: .becameOffscreen, bundleIdentifier: "example.bar"))
    case "unexpectedlyVisible":
      .failure(.init(visibilityChange: .becameOnscreen, bundleIdentifier: "example.bar"))
    default: .success(inspection)
    }
    if ["movingControls", "returningHidden"].contains(event) {
      #expect(!sample.needsRowRescan(after: result))
      #expect(!sample.needsRowRescan(after: result, returnedBundle: "example.other"))
    }
    #expect(sample.needsRowRescan(after: result, returnedBundle: "example.bar")
      == ["firstReturn", "secondReturn", "external", "lostRow", "missingWindow", "movingControls",
        "returningHidden"].contains(event))
  }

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

  @Test("A repeated runtime ID does not give a different owner the replacement window")
  func repeatedRuntimeID() throws {
    let assessor = IdentityAssessor()
    let peer = item(bundle: "example.peer", window: 10)
    let before = assessor.classify([peer, item(window: 20)])
    let after = assessor.classify([peer, item(window: 21)])
    let changes = AppModel.keyedChanges(from: before, to: after)
    #expect(changes.count == 1)
    let change = try #require(changes.first)
    #expect(change.key == "example.timer" && change.windowReplaced && change.isSourceReturn)
  }

  @Test("Dynamic titles, geometry, and ordering do not change source identity")
  func metadataChangesRemainConcealed() {
    let before = IdentityAssessor().classify([item(identifier: "primary", window: 1)])
    let after = IdentityAssessor().classify([
      item(index: 2, identifier: "primary", title: "updated", x: -300, window: 1),
    ])
    #expect(!reveals(AppModel.keyedChanges(from: before, to: after)))
  }

  @Test("A retained Dropdown action expires only when its own published binding breaks",
    arguments: ["missing", "duplicate", "process", "window", "identifier", "unbound", "protected",
      "reassigned", "forgotten", "reordered", "geometry", "unchanged", "rank", "namedSibling"])
  func dropdownSelectionContinuity(_ event: String) throws {
    let assessor = IdentityAssessor()
    func group(window: UInt32? = 10, pid: Int32 = 10, name: String = "primary",
      updated: Bool = false) -> [ClassifiedSourceItem] {
      let rank = event == "rank"
      let source = item(pid: pid, index: updated ? 3 : 0, identifier: rank ? nil : name,
        title: updated ? "changed" : "ready", x: updated ? -400 : 1100, window: window)
      if rank || event == "namedSibling" {
        return assessor.classify([source, item(index: 1, identifier: rank ? nil : "other", window: 99)])
      }
      return assessor.classify([source])
    }
    let initial = group()
    let key = try #require(initial.first?.identity.persistentKey)
    let peer = try #require(assessor.classify([item(bundle: "example.peer", pid: 44, window: 42)]).first)
    let saved = SavedLayout(items: [SavedItem(id: key, placement: .dropdown),
      SavedItem(id: "example.peer", placement: .dropdown)])
    typealias Selection = AppModel.DropdownSelection
    let index = InventoryIndex(initial + [peer])
    let before = Selection.updated(for: saved, inventory: index, previous: [:])
    let original = try #require(before[key])
    var middle = initial
    var layout = saved
    switch event {
    case "missing": middle = []
    case "duplicate": middle += initial
    case "process": middle = group(pid: 25)
    case "window", "rank", "namedSibling": middle = group(window: 11)
    case "identifier": middle = group(name: "different")
    case "unbound": middle = group(window: nil)
    case "protected":
      middle = [.init(observation: original.item.observation, identity: original.item.identity,
        manageability: .protected)]
    case "reassigned": layout.items[0].placement = .alwaysHidden
    case "forgotten": layout.items.removeFirst()
    case "reordered": layout.items.reverse()
    case "geometry": middle = group(updated: true)
    default: break
    }
    let during = Selection.updated(for: layout, inventory: InventoryIndex(middle + [peer]), previous: before)
    let after = Selection.updated(for: saved, inventory: index, previous: during)
    let current = try #require(after[key])
    let continuous = ["geometry", "unchanged", "reordered", "namedSibling"].contains(event)
    #expect((original.id == current.id) == continuous)
    #expect(current.item == original.item)
    #expect(after["example.peer"]?.id == before["example.peer"]?.id)
    if continuous { #expect(during[key]?.item == middle.first) }
    if ["missing", "duplicate", "reassigned", "forgotten"].contains(event) { #expect(during[key] == nil) }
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

  @Test("An AX identifier change on the same window cannot authorize an automatic drag",
    arguments: ["added", "removed", "changed", "relaunch", "replacement"])
  func sameWindowIdentifierChange(_ scenario: String) {
    let assessor = IdentityAssessor()
    let old = assessor.classify([item(identifier: scenario == "added" ? nil : "original", window: 10)])
    let current = assessor.classify([item(pid: scenario == "relaunch" ? 11 : 10,
      identifier: scenario == "removed" ? nil : "other", window: scenario == "replacement" ? 11 : 10)])
    let changes = AppModel.keyedChanges(from: old, to: current)
    let returned = ["relaunch", "replacement"].contains(scenario)
    #expect(AppModel.returnedHiddenKeys(changes, hidden: hidden).contains("example.timer") == returned)
    #expect(changes.contains { AppModel.rebindsProcess($0, hidden: hidden) } == returned)
  }

  @Test("Switching AX owners cannot restart a return on a continuously present hidden window",
    arguments: ["process", "samePID", "changed", "anonymous", "timeout", "gone", "replacement", "reuse", "newOwner"])
  func overlappingHiddenOwners(_ scenario: String) {
    let owner = "example.timer"
    let identifier = scenario == "anonymous" ? nil : "primary"
    let rivalPID: Int32 = scenario == "samePID" ? 10 : 30
    func source(_ pid: Int32, _ id: UInt32, _ name: String?) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify([item(pid: pid, identifier: name, window: id)])
    }
    func window(_ pid: Int32, _ id: UInt32) -> StatusWindowState {
      .init(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: id == 10 ? -240 : 1100, y: 0, width: 24, height: 24), isOnscreen: id != 10)
    }
    let old = window(10, 10)
    let rival = source(rivalPID, 20, identifier)
    var history = AppModel.HiddenWindowHistory()
    history.record(.init(observed: source(10, 10, identifier), statusWindows: [old],
      changes: [], known: known, hidden: hidden), readiness: .complete)
    let remaining = scenario == "gone" ? [] : [old]
    history.record(.init(observed: rival, statusWindows: remaining + [window(rivalPID, 20)],
      changes: [], known: known, hidden: hidden), readiness: scenario == "timeout" ? .protectedTimeouts : .complete)

    let pid: Int32 = ["reuse", "newOwner"].contains(scenario) ? 40 : 10
    let id: UInt32 = ["replacement", "newOwner"].contains(scenario) ? 30 : 10
    let current = source(pid, id, scenario == "changed" ? "updated" : identifier)
    let changes = AppModel.keyedChanges(from: rival, to: current,
      continuingHiddenWindow: { history.contains($0, hidden: hidden) })
    let returned = ["gone", "replacement", "reuse", "newOwner"].contains(scenario)
    #expect(AppModel.returnedHiddenKeys(changes, hidden: hidden).contains(owner) == returned)
    // A continuing window needs a separate, fresh binding check.
    #expect(changes.contains { AppModel.rebindsProcess($0, hidden: hidden) } == returned)
    #expect(!reveals(changes))
  }

  @Test("An offscreen singleton needs a fresh binding to recover its hidden owner after AX switches",
    arguments: ["direct", "renamed", "gap", "settled", "placeholder", "extra", "rival", "differentWindow",
      "differentPID", "missing", "frame", "visible", "menuBar", "alreadyBound",
      "replacement", "replacementExtra", "replacementRival", "replacementMissing"])
  func recoveredHiddenOwner(_ scenario: String) {
    let key = "example.timer"
    let frame = ItemFrame(x: -240, y: 0, width: 24, height: 24)
    let replacement = scenario.hasPrefix("replacement")
    let visible = scenario == "visible"
    let extra = scenario == "extra" || scenario == "replacementExtra"
    let competing = scenario == "rival" || scenario == "replacementRival"
    let missing = scenario == "missing" || scenario == "replacementMissing"
    func observation(pid: Int32, id: UInt32, placeholder: Bool = false) -> RawSourceItemObservation {
      RawSourceItemObservation(runtimeID: "\(pid):0", processIdentifier: pid, bundleIdentifier: key,
        applicationName: nil, role: placeholder ? "UnverifiedStatusWindow" : "AXMenuBarItem",
        frame: frame, actions: placeholder ? [] : ["AXPress"],
        metadata: .init(identifierCandidate: pid == 10 && scenario == "renamed" ? "updated" : nil),
        observedOrder: 0, isOnscreen: visible, statusWindowIdentifier: id)
    }
    let rival = observation(pid: 30, id: 20)
    let fallback = observation(pid: 30, id: 20, placeholder: true)
    var observations = [observation(pid: 10, id: 10, placeholder: scenario == "placeholder")]
    if competing { observations.append(fallback) }
    let current = IdentityAssessor().classify(observations)
    let previous = scenario == "settled" ? current : IdentityAssessor().classify([scenario == "gap" ? fallback : rival])
    let changes = AppModel.keyedChanges(from: previous, to: current, continuingHiddenWindow: { _ in !replacement })
    var windows = [StatusWindowState(processIdentifier: scenario == "differentPID" ? 11 : 10,
      windowIdentifier: scenario == "differentWindow" ? 11 : 10,
      frame: scenario == "frame" ? ItemFrame(x: -400, y: 0, width: 24, height: 24) : frame, isOnscreen: visible)]
    if extra || competing {
      windows.append(.init(processIdentifier: extra ? 10 : 30,
        windowIdentifier: 20, frame: frame, isOnscreen: false))
    }
    var sample = AppModel.PreparedInventory(observed: current, statusWindows: missing ? nil : windows,
      changes: changes, known: known, hidden: scenario == "menuBar" ? [] : hidden)
    sample.proposeHiddenOwners(current: [key: scenario == "alreadyBound" ? 10 : 30])
    let restored = ["direct", "renamed", "gap", "settled", "replacement"].contains(scenario)
    #expect(sample.proposedOwners == (restored ? [key: 10] : [:]))
    #expect(AppModel.returnedHiddenKeys(changes, hidden: sample.hidden).contains(key) == replacement)
  }

  @Test("Launch tracks new hidden windows without mistaking an AX gap for a relaunch",
    arguments: ["initial", "windowOnly", "missingTwice", "new", "lateAX", "restart", "recreate", "gone", "menuBar"])
  func hiddenWindowContinuity(_ scenario: String) {
    let hidden = scenario == "menuBar" ? Set<String>() : self.hidden
    let original = IdentityAssessor().classify([item(identifier: "primary", window: 10)])
    let frame = ItemFrame(x: -200, y: 0, width: 24, height: 24)
    let window = StatusWindowState(processIdentifier: 10, windowIdentifier: 10, frame: frame, isOnscreen: false)
    var history = AppModel.HiddenWindowHistory()
    func observe(_ sources: [ClassifiedSourceItem], _ windows: [StatusWindowState]) {
      history.record(.init(observed: sources, statusWindows: windows, changes: [], known: known, hidden: hidden),
        readiness: .complete)
    }
    #expect(!history.watches(.launch, concealed: false))
    let present = !["new", "lateAX"].contains(scenario)
    observe(present && scenario != "windowOnly" ? original : [], present ? [window] : [])
    #expect(history.watches(.launch, concealed: false))
    #expect(!history.watches(.paused, concealed: false))
    #expect(!history.watches(.temporary, concealed: false))
    if scenario != "new" { observe([], scenario == "gone" ? [] : [window]) }
    if scenario == "missingTwice" { observe([], [window]) }
    let next = IdentityAssessor().classify([item(pid: scenario == "restart" ? 11 : 10,
      identifier: "changed", window: scenario == "recreate" ? 11 : 10)])
    let changes = AppModel.keyedChanges(from: [], to: next,
      continuingHiddenWindow: { history.contains($0, hidden: hidden) })
    let returned = ["new", "lateAX", "restart", "recreate", "gone", "menuBar"].contains(scenario)
    #expect(changes.contains { $0.isSourceReturn } == returned)
    #expect(AppModel.returnedHiddenKeys(changes, hidden: hidden).contains("example.timer") == (returned && !hidden.isEmpty))
  }

  @Test("A protected timeout preserves other hidden bindings without adopting the placeholder",
    arguments: ["original", "mirror", "renamed", "newPID", "newWindow", "placeholder",
      "gone", "denied", "budget", "unaccounted", "stale"])
  func protectedHiddenContinuity(_ scenario: String) {
    let snapshot = TimeoutInventory.snapshot(scenario)
    let hidden: Set<String> = ["example.hidden", "example.slow"]
    let sample = AppModel.PreparedInventory(observed: snapshot.items, statusWindows: snapshot.statusWindows,
      changes: [], known: hidden, hidden: hidden)
    var history = AppModel.HiddenWindowHistory()
    history.record(sample, readiness: snapshot.layoutReadiness)
    let accepted = !["denied", "budget", "unaccounted", "stale"].contains(scenario)
    #expect(history.watches(.launch, concealed: false) == accepted)
    // An intervening complete poll has only the native window for the
    // healthy owner. Neither owner supplied an actionable AX item.
    let window = StatusWindowState(processIdentifier: 100, windowIdentifier: 100,
      frame: ItemFrame(x: -240, y: 0, width: 38, height: 37), isOnscreen: false)
    if accepted && scenario != "placeholder" {
      let gap = AppModel.PreparedInventory(observed: [], statusWindows: scenario == "gone" ? [] : [window],
        changes: [], known: hidden, hidden: hidden)
      history.record(gap, readiness: .complete)
    }
    let placeholder = scenario == "placeholder"
    let owner = placeholder ? "example.slow" : "example.hidden"
    let pid: Int32 = placeholder ? 102 : scenario == "newPID" ? 101 : 100
    let id: UInt32 = placeholder ? 102 : scenario == "newWindow" ? 101 : 100
    let next = IdentityAssessor().classify([item(bundle: owner, pid: pid,
      identifier: scenario == "renamed" ? "other" : nil, window: id)])
    let changes = AppModel.keyedChanges(from: [], to: next,
      continuingHiddenWindow: { history.contains($0, hidden: hidden) })
    let continuing = ["original", "mirror", "renamed"].contains(scenario)
    #expect(AppModel.returnedHiddenKeys(changes, hidden: hidden).contains(owner) == !continuing)
    #expect(changes.contains { AppModel.rebindsProcess($0, hidden: hidden) } == !continuing)
  }

  @Test("Only a new offscreen hidden window can carry its original wait through recovery",
    arguments: ["waiting", "expired", "existing", "noWindows", "duplicate", "otherOwner", "visible",
      "outside", "newIdentifier", "unassigned", "noAX", "secondWindow"])
  func pendingOffscreenReturn(_ scenario: String) throws {
    let key = "example.timer"
    let now = Date()
    let frame = ItemFrame(x: -240, y: 0, width: 24, height: 24)
    let visible = scenario == "visible"
    func observation(_ identifier: String) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "test", processIdentifier: 10,
        bundleIdentifier: key, applicationName: nil, role: scenario == "noAX" ? "UnverifiedStatusWindow" : "AXMenuBarItem",
        frame: frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(identifierCandidate: identifier),
        observedOrder: 0, isOnscreen: visible, statusWindowIdentifier: 5)])
    }
    func window(_ id: UInt32) -> StatusWindowState {
      StatusWindowState(processIdentifier: scenario == "otherOwner" ? 11 : 10, windowIdentifier: id,
        frame: scenario == "outside" ? ItemFrame(x: 0, y: 0, width: 24, height: 24) : frame, isOnscreen: visible)
    }
    let windows = [window(5)] + (scenario == "duplicate" ? [window(5)] : scenario == "secondWindow" ? [window(6)] : [])
    let original = observation("initial")
    func sample(_ before: [ClassifiedSourceItem], _ items: [ClassifiedSourceItem]) -> AppModel.PreparedInventory {
      .init(observed: items, statusWindows: scenario == "noWindows" ? nil : windows,
        changes: AppModel.keyedChanges(from: before, to: items), known: known,
        hidden: scenario == "unassigned" ? [] : hidden)
    }
    let initial = sample(scenario == "existing" ? original : [], original)
    let pending = AppModel.offscreenReturns(in: initial, retaining: [:], now: now)
    guard ["waiting", "expired", "newIdentifier"].contains(scenario) else {
      #expect(pending.isEmpty)
      return
    }
    let first = try #require(pending[key])
    #expect(!first.canAttempt(now: now))
    #expect(first.awaitingVisibilityUntil == now.addingTimeInterval(7))
    let next = sample(original, scenario == "newIdentifier" ? observation("changed") : original)
    let later = AppModel.offscreenReturns(in: next, retaining: pending,
      now: now.addingTimeInterval(scenario == "expired" ? 7 : 6))
    if scenario == "waiting" {
      #expect(later[key]?.awaitingVisibilityUntil == first.awaitingVisibilityUntil)
    } else {
      #expect(later.isEmpty)
    }
  }

  @Test("An AX gap preserves only the remaining wait for one bound hidden window",
    arguments: ["missing", "twice", "fallback", "expired", "noWindow", "reused", "second", "duplicate",
      "unrepresented", "conflict", "otherBundle", "otherPID", "otherID", "badFrame", "menuBar", "reidentified"])
  func hiddenReturnAXGap(_ scenario: String) throws {
    let key = "example.timer", now = Date(timeIntervalSince1970: 100)
    let frame = ItemFrame(x: -240, y: 0, width: 24, height: 24)
    let visible = ItemFrame(x: 1250, y: 0, width: 24, height: 24)
    func source(_ identifier: String, fallback: Bool = false) -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "test",
        processIdentifier: fallback && scenario == "otherPID" ? 11 : 10,
        bundleIdentifier: fallback && scenario == "otherBundle" ? "example.unknown" : key, applicationName: nil,
        role: fallback ? "UnverifiedStatusWindow" : "AXMenuBarItem", frame: fallback ? visible : frame,
        actions: fallback ? [] : ["AXPress"], metadata: .init(identifierCandidate: fallback ? nil : identifier),
        observedOrder: 0, isOnscreen: fallback, statusWindowIdentifier: fallback && scenario == "otherID" ? 6 : 5)])[0]
    }
    let item = source("initial")
    let window = StatusWindowState(processIdentifier: 10, windowIdentifier: 5, frame: frame, isOnscreen: false)
    let first = AppModel.PreparedInventory(observed: [item], statusWindows: [window],
      changes: AppModel.keyedChanges(from: [], to: [item]), known: known, hidden: hidden)
    let pending = AppModel.offscreenReturns(in: first, retaining: [:], now: now)
    let deadline = try #require(pending[key]?.awaitingVisibilityUntil)
    var windows = [window]
    var observed: [ClassifiedSourceItem] = []
    switch scenario {
    case "noWindow": windows = []
    case "reused": windows = [.init(processIdentifier: 11, windowIdentifier: 5, frame: frame, isOnscreen: false)]
    case "second": windows.append(.init(processIdentifier: 10, windowIdentifier: 6, frame: frame, isOnscreen: false))
    case "duplicate": windows.append(window)
    case "fallback", "unrepresented", "conflict", "otherBundle", "otherPID", "otherID", "badFrame":
      windows = [.init(processIdentifier: 10, windowIdentifier: 5,
        frame: scenario == "badFrame" ? frame : visible, isOnscreen: true)]
      if scenario != "unrepresented" { observed = [source("", fallback: true)] }
      if scenario == "conflict" { observed += observed }
    default: break
    }
    let gap = AppModel.PreparedInventory(observed: observed, statusWindows: windows,
      changes: AppModel.keyedChanges(from: [item], to: observed), known: known, hidden: scenario == "menuBar" ? [] : hidden)
    let during = AppModel.offscreenReturns(in: gap, retaining: pending,
      now: scenario == "expired" ? deadline : now.addingTimeInterval(3))
    #expect(AppModel.offscreenReturns(in: gap, retaining: [:], now: now).isEmpty)
    guard ["missing", "twice", "fallback", "reidentified"].contains(scenario) else {
      #expect(during.isEmpty)
      return
    }
    let later = scenario == "twice"
      ? AppModel.offscreenReturns(in: gap, retaining: during, now: now.addingTimeInterval(5)) : during
    let retained = try #require(later[key])
    #expect(retained.hadAXGap && retained.awaitingVisibilityUntil == deadline)
    #expect(!retained.canAttempt(now: now.addingTimeInterval(6)))
    let current = scenario == "reidentified" ? source("changed") : item
    let rebound = AppModel.PreparedInventory(observed: [current], statusWindows: [window],
      changes: AppModel.keyedChanges(from: observed, to: [current], continuingHiddenWindow: { _ in true }),
      known: known, hidden: hidden)
    let final = AppModel.offscreenReturns(in: rebound, retaining: later, now: now.addingTimeInterval(6))
    if scenario == "reidentified" { #expect(final.isEmpty) }
    else { #expect(final[key]?.awaitingVisibilityUntil == deadline) }
    #expect(AppModel.offscreenReturns(in: rebound, retaining: later, now: deadline).isEmpty)
  }

  @Test("A menu delaying the first hidden drag keeps only the original AX recovery deadline",
    arguments: ["onArrival", "offscreenFirst", "twice", "expired", "changed", "posted", "returned", "extra", "noPlaceholder"])
  func delayedHiddenDrag(_ scenario: String) throws {
    let now = Date(timeIntervalSince1970: 100), deadline = now.addingTimeInterval(7)
    let visible = ItemFrame(x: 1250, y: 0, width: 24, height: 24)
    let hidden = ItemFrame(x: -240, y: 0, width: 24, height: 24)
    func source(onscreen: Bool = true, fallback: Bool = false, identifier: String = "original") -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "test", processIdentifier: 10,
        bundleIdentifier: "example.timer", applicationName: nil, role: fallback ? "UnverifiedStatusWindow" : "AXMenuBarItem",
        frame: onscreen ? visible : hidden, actions: fallback ? [] : ["AXPress"],
        metadata: .init(identifierCandidate: fallback ? nil : identifier), observedOrder: 0,
        isOnscreen: onscreen, statusWindowIdentifier: 5)])[0]
    }
    let initial = source(onscreen: scenario != "offscreenFirst")
    var repair = AppModel.HiddenSourceRepair(source: initial, awaitingVisibilityUntil: deadline)
    repair.confirmVisibility()
    #expect(repair.canAttempt(now: deadline))
    if scenario == "posted" {
      let posted = repair.takeAttempt(now: now)
      #expect(posted)
    }
    let returned = scenario == "returned"
    let observed = returned || scenario == "noPlaceholder" ? [] : [source(fallback: true)]
    var windows = [StatusWindowState(processIdentifier: 10, windowIdentifier: 5,
      frame: returned ? hidden : visible, isOnscreen: !returned)]
    if scenario == "extra" {
      windows.append(.init(processIdentifier: 10, windowIdentifier: 6, frame: hidden, isOnscreen: false))
    }
    let gap = repair.waitingWithoutAX(in: observed, windows: windows,
      now: scenario == "expired" ? deadline : now.addingTimeInterval(2))
    guard ["onArrival", "offscreenFirst", "twice", "changed"].contains(scenario) else {
      #expect(gap == nil)
      return
    }
    var waiting = try #require(gap)
    if scenario == "twice" {
      waiting.confirmVisibility()
      waiting = try #require(waiting.waitingWithoutAX(in: observed, windows: windows, now: now.addingTimeInterval(5)))
    }
    #expect(waiting.awaitingVisibilityUntil == deadline && waiting.hadAXGap)
    #expect(!waiting.canAttempt(now: now.addingTimeInterval(6)))
    #expect(waiting.waitingWithoutAX(in: observed, windows: windows, now: deadline) == nil)
    let current = source(identifier: scenario == "changed" ? "other" : "original")
    #expect(waiting.matches(current) == (scenario != "changed"))
    waiting.confirmVisibility()
    var pending: AppModel.HiddenSourceRepair? = waiting
    let allowed = AppModel.takePlacementAttempt(automatic: true, repair: &pending, source: current,
      now: now.addingTimeInterval(6))
    #expect(allowed == (scenario != "changed"))
    #expect(pending?.attempts == (allowed ? 1 : 0))
  }

  @Test("A delayed batch rechecks singleton continuity before the first press",
    arguments: ["initial", "rebound", "gap", "timeout", "expired", "extra", "renamed", "otherPID", "priorAttempt"])
  func delayedBatchBinding(_ scenario: String) throws {
    let now = Date(timeIntervalSince1970: 100), deadline = now.addingTimeInterval(7)
    let frame = ItemFrame(x: 1250, y: 0, width: 24, height: 24)
    func source(_ fallback: Bool = false, pid: Int32 = 10, identifier: String = "timer") -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "test", processIdentifier: pid,
        bundleIdentifier: "example.timer", applicationName: nil, role: fallback ? "UnverifiedStatusWindow" : "AXMenuBarItem",
        frame: frame, actions: fallback ? [] : ["AXPress"], metadata: .init(identifierCandidate: fallback ? nil : identifier),
        observedOrder: 0, isOnscreen: true, statusWindowIdentifier: 5)])[0]
    }
    let item = source()
    var windows = [StatusWindowState(processIdentifier: 10, windowIdentifier: 5, frame: frame, isOnscreen: true)]
    var repair = AppModel.HiddenSourceRepair(source: item, awaitingVisibilityUntil: deadline)
    repair.confirmVisibility()
    if scenario != "initial" && scenario != "gap" {
      repair = try #require(repair.waitingWithoutAX(in: [source(true)], windows: windows, now: now))
      repair.confirmVisibility()
    }
    if scenario == "priorAttempt" {
      let prior = repair.takeAttempt(now: now)
      #expect(prior)
    }
    let started = repair.takeAttempt(now: now.addingTimeInterval(3))
    #expect(started)
    if scenario == "extra" {
      windows.append(.init(processIdentifier: 10, windowIdentifier: 6, frame: frame, isOnscreen: false))
    }
    let observed: [ClassifiedSourceItem] = switch scenario {
    case "initial", "rebound", "extra": [item]
    case "renamed": [source(identifier: "new")]
    case "otherPID": [source(pid: 20)]
    default: [source(true)]
    }
    let accepted = repair.acceptsDragInventory(observed, windows: windows)
    #expect(accepted == ["initial", "rebound"].contains(scenario))
    if accepted { return }
    let waiting = repair.interruptedBeforeDrag(in: observed, windows: windows,
      now: scenario == "expired" ? deadline : now.addingTimeInterval(4))
    guard scenario == "gap" || scenario == "timeout" else {
      #expect(waiting == nil)
      return
    }
    var resumed = try #require(waiting)
    #expect(resumed.attempts == 0 && resumed.awaitingVisibilityUntil == deadline && resumed.hadAXGap)
    #expect(!resumed.canAttempt(now: now.addingTimeInterval(6)))
    resumed.confirmVisibility()
    #expect(!resumed.canAttempt(now: now.addingTimeInterval(5.99)))
    #expect(resumed.canAttempt(now: now.addingTimeInterval(6)))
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

  @Test("A manual reorder supersedes clipped insertions without giving them a new retry budget")
  func reorderInterruptedReturns() throws {
    let left = "example.left", right = "example.right", visible = "example.visible"
    let assessor = IdentityAssessor()
    let a = try #require(assessor.classify([item(bundle: left, window: 10)]).first)
    let b = try #require(assessor.classify([item(bundle: right, pid: 20, window: 20)]).first)
    let peer = try #require(assessor.classify([item(pid: 30, window: 30)]).first)
    let now = Date(timeIntervalSince1970: 100)
    var pending = AppModel.HiddenSourceRepair(source: b, toHidden: false, clippedReturnOrder: 0)
    let started = pending.takeAttempt(now: now)
    #expect(started)
    pending.awaitingVisibilityUntil = now.addingTimeInterval(7)
    var repairs = [
      left: AppModel.HiddenSourceRepair(source: a, toHidden: false, clippedReturnOrder: 1),
      right: pending, "example.timer": AppModel.HiddenSourceRepair(source: peer),
    ]
    AppModel.reorderInterruptedReturns([right, left, visible], repairs: &repairs)
    #expect(repairs[left]?.clippedReturnOrder == 0)
    #expect(repairs[right]?.clippedReturnOrder == 1)
    #expect(repairs[right]?.attempts == 1)
    #expect(repairs[right]?.notBefore == pending.notBefore)
    #expect(repairs[right]?.awaitingVisibilityUntil == pending.awaitingVisibilityUntil)

    AppModel.reorderInterruptedReturns([right, visible, left], repairs: &repairs)
    #expect(repairs[left] == nil)
    #expect(repairs[right]?.clippedReturnOrder == 0)
    #expect(repairs["example.timer"]?.toHidden == true)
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
      let deferred = AppModel.deferAutomaticPlacementFailure(error, repair: &repair, dragStarted: false)
      #expect(deferred)
      #expect(repair?.attempts == 0)
      #expect(repair?.canAttempt(now: now.addingTimeInterval(Double(attempt * 3) + 1)) == false,
        "A transient refund must retain the three-second pause.")
    }
    let healthy = AppModel.takePlacementAttempt(automatic: true, repair: &repair, source: source,
      now: now.addingTimeInterval(15))
    #expect(healthy)
    let refused = AppModel.deferAutomaticPlacementFailure(AppError.message("App refused movement"),
      repair: &repair, dragStarted: false)
    #expect(!refused)
    #expect(repair?.attempts == 1)
  }

  @Test("An interrupted posted drag consumes one attempt even after its emergency release",
    arguments: ["motion", "inventory", "display", "relay", "refused", "replacement"])
  func interruptedPostedRepair(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    var repair: AppModel.HiddenSourceRepair? = .init(source: source, toHidden: false)
    let now = Date(timeIntervalSince1970: 100)
    for index in 0..<3 {
      let time = now.addingTimeInterval(Double(index * 3))
      let started = AppModel.takePlacementAttempt(automatic: true, repair: &repair, source: source, now: time)
      #expect(started)
      if scenario == "display" || scenario == "relay" {
        repair?.cancelAttempt(for: source, displayChanged: scenario == "display", dragStarted: true)
      } else if scenario != "refused" || index < 2 {
        let error = scenario == "motion" ? NativeMenuActionError.inputInterrupted : .inventoryUnavailable
        let deferred = AppModel.deferAutomaticPlacementFailure(error, repair: &repair, dragStarted: true)
        #expect(deferred)
      }
      #expect(repair?.attempts == index + 1)
      #expect(repair?.canAttempt(now: time.addingTimeInterval(2.99)) == false)
    }
    #expect(repair?.exhausted == true)
    #expect(repair?.canAttempt(now: .distantFuture) == false)
    #expect(repair?.lastAttempt == (scenario == "refused" ? .unverified : .interrupted))
    #expect(repair?.needsSafetyReveal == (scenario == "refused"))
    if scenario == "replacement" {
      repair?.source = try #require(IdentityAssessor().classify([item(pid: 20, window: 10)]).first)
      #expect(repair?.lastAttempt == nil)
      #expect(repair?.needsSafetyReveal == false)
      #expect(repair?.exhausted == true)
    }
  }

  @Test("A skipped clipped return retains the original cooldown and limit without carrying a native target",
    arguments: [1, 2, 3], [false, true])
  func skippedReturnBudget(_ attempts: Int, _ replaced: Bool) throws {
    let source = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    let next = try #require(IdentityAssessor().classify([item(pid: replaced ? 20 : 10, window: 10)]).first)
    let now = Date(timeIntervalSince1970: 100)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: false, clippedReturnOrder: 1)
    var slot: AppModel.ClippedSlot?
    for index in 0..<attempts {
      let started = repair.takeAttempt(now: now.addingTimeInterval(Double(index * 3)))
      #expect(started)
      repair.cancelAttempt(for: source, displayChanged: true, dragStarted: true)
      slot = repair.skipping(order: 1, predecessors: index == 0 ? ["example.left"] : [], prior: slot)
    }
    let resumed = AppModel.HiddenSourceRepair.returning(next, slot: slot)
    #expect(slot?.predecessors == ["example.left"])
    #expect(resumed.clippedReturnOrder == 1)
    #expect(resumed.matches(next))
    #expect(resumed.matches(source) == !replaced)
    #expect(resumed.lastAttempt == nil)
    #expect(!resumed.needsSafetyReveal)
    #expect(resumed.attempts == attempts)
    #expect(!resumed.canAttempt(now: repair.notBefore.addingTimeInterval(-0.1)))
    #expect(resumed.canAttempt(now: repair.notBefore) == (attempts < 3))
  }

  @Test("An AX gap cannot rearm a mirror wait on the same window or change its identity",
    arguments: ["original", "renamed", "window", "pid", "noWindow", "hidden", "noWait", "missingID"])
  func clippedMirrorContinuity(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([
      item(identifier: "primary", window: scenario == "missingID" ? nil : 10)
    ]).first)
    let deadline = Date(timeIntervalSince1970: 107)
    let repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden",
      clippedReturnOrder: 0, awaitingVisibilityUntil: scenario == "noWait" ? nil : deadline)
    if ["hidden", "noWait", "missingID"].contains(scenario) {
      #expect(repair.waitingWindow == nil)
      return
    }
    let watch = try #require(repair.waitingWindow)
    let id: UInt32 = scenario == "window" ? 11 : 10
    let pid: Int32 = scenario == "pid" ? 11 : 10
    let primary = StatusWindowState(processIdentifier: pid, windowIdentifier: id,
      frame: ItemFrame(x: -900, y: 0, width: 24, height: 24), isOnscreen: false)
    let mirror = StatusWindowState(processIdentifier: 10, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: -1080, width: 24, height: 24), isOnscreen: true)
    let windows = scenario == "noWindow" ? [mirror] : [primary, mirror]
    #expect(watch.isPresent(in: windows) == ["original", "renamed"].contains(scenario))
    let next = try #require(IdentityAssessor().classify([
      item(pid: pid, identifier: scenario == "renamed" ? "other" : "primary", window: id)
    ]).first)
    // Window continuity vetoes a restart even if the AX identifier changed.
    // Authorizing the next press requires a stronger match and a cleared wait.
    #expect(watch.matches(next) == (pid == 10 && id == 10))
    #expect(repair.matches(next) == (pid == 10 && id == 10 && scenario != "renamed"))
    #expect(!repair.canAttempt(now: deadline.addingTimeInterval(-0.1)))
    #expect(!repair.canAttempt(now: deadline))
    #expect(!repair.canAttempt(now: deadline.addingTimeInterval(1)))
  }

  @Test("A measured mirror preserves the return deadline without authorizing another AX identity",
    arguments: ["original", "copy", "renamed", "reused", "otherOwner", "newWindow",
      "unknownRow", "sameRow", "differentWidth", "duplicate", "restart"])
  func survivingReturnMirror(_ scenario: String) throws {
    let frame = ItemFrame(x: -920, y: 0, width: 24, height: 24)
    let primary = StatusWindowState(processIdentifier: 10, windowIdentifier: 10, frame: frame, isOnscreen: false)
    let source = try #require(IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "10:0",
      processIdentifier: 10, bundleIdentifier: "example.timer", applicationName: "Fixture", role: "AXMenuBarItem",
      frame: frame, actions: ["AXPress"], metadata: .init(identifierCandidate: "original"),
      observedOrder: 0, isOnscreen: false, statusWindowIdentifier: 10)]).first)
    let y: Double = scenario == "sameRow" ? 0 : -1080
    let row = ItemFrame(x: 0, y: y, width: 1728, height: 24)
    let copy = StatusWindowState(processIdentifier: scenario == "otherOwner" ? 11 : 10, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: y, width: scenario == "differentWidth" ? 28 : 24, height: 24),
      isOnscreen: true, menuBarRow: scenario == "unknownRow" ? nil : row)
    let deadline = Date(timeIntervalSince1970: 107)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: false, clippedReturnOrder: 0,
      awaitingVisibilityUntil: deadline)
    let windows = scenario == "duplicate" ? [primary, copy, copy] : [primary, copy]
    let mirrors = AppModel.returnMirrorIDs(source, boundary: ItemFrame(x: -600, y: 0, width: 1730, height: 24),
      windows: windows)
    repair.observeReturnWindows(mirrors: mirrors, in: windows)
    let valid = !["otherOwner", "unknownRow", "sameRow", "differentWidth", "duplicate"].contains(scenario)
    let watch = try #require(repair.waitingWindow)
    #expect(watch.isPresent(in: [copy]) == valid)
    #expect(!watch.isPresent(in: []))
    #expect(watch.isPresent(in: [primary]))
    let pid: Int32 = scenario == "reused" || scenario == "restart" ? 11 : 10
    let id: UInt32 = scenario == "original" ? 10 : scenario == "newWindow" ? 13 : 12
    let rebound = try #require(IdentityAssessor().classify([
      item(pid: pid, identifier: scenario == "renamed" ? "other" : "original", window: id)
    ]).first)
    #expect(watch.matches(rebound) == (valid && pid == 10 && id != 13))
    #expect(repair.blocksRebinding(to: rebound) == (scenario == "original" || scenario == "renamed"))
    #expect(repair.matches(rebound) == (scenario == "original"))
    #expect(!repair.canAttempt(now: deadline))
    if scenario == "restart" {
      repair.source = rebound
      #expect(repair.returnWindowIDs.isEmpty)
      #expect(repair.waitingWindow?.isPresent(in: [copy]) == false)
    }
  }

  @Test("A rotating offscreen copy keeps the original wait while a second mirror is visible",
    arguments: ["copy", "oldPrimary", "secondSwitch", "removed", "otherPID", "unmeasured", "newProcess"])
  func rotatingReturnMirrors(_ scenario: String) throws {
    func source(_ id: UInt32, pid: Int32 = 10, identifier: String = "timer") throws -> ClassifiedSourceItem {
      try #require(IdentityAssessor().classify([item(pid: pid, identifier: identifier, window: id)]).first)
    }
    func window(_ id: UInt32, visible: Bool = false, pid: Int32 = 10) -> StatusWindowState {
      StatusWindowState(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: visible ? 1300 : -900, y: -1080 * Double(id - 10), width: 24, height: 24),
        isOnscreen: visible)
    }
    let deadline = Date(timeIntervalSince1970: 107)
    var repair = AppModel.HiddenSourceRepair(source: try source(10), toHidden: false,
      clippedReturnOrder: 0, awaitingVisibilityUntil: deadline)
    repair.observeReturnWindows(mirrors: [11, 12], in: [window(10), window(11, visible: true), window(12, visible: true)])
    if scenario == "oldPrimary" || scenario == "secondSwitch" { repair.source = try source(11) }
    var windows = [window(10), window(12, visible: true), window(13)]
    if scenario != "removed" { windows.append(window(11, pid: scenario == "otherPID" ? 20 : 10)) }
    repair.observeReturnWindows(mirrors: [12], in: windows)
    if scenario == "secondSwitch" {
      repair.source = try source(12)
      repair.observeReturnWindows(mirrors: [10], in: [window(10, visible: true), window(11), window(12)])
    }
    if scenario == "newProcess" { repair.source = try source(10, pid: 20) }
    let id: UInt32 = scenario == "oldPrimary" ? 10 : scenario == "unmeasured" ? 13 : 11
    let surviving = ["copy", "oldPrimary", "secondSwitch"].contains(scenario)
    let watch = try #require(repair.waitingWindow)
    let changed = try source(id, identifier: "other")
    #expect(watch.isPresent(in: [window(id)]) == surviving)
    #expect(repair.blocksRebinding(to: changed) == surviving)
    #expect(!repair.matches(changed))
    #expect(!repair.canAttempt(now: deadline))
    #expect(repair.awaitingVisibilityUntil == deadline)
  }

  @Test("A settled return follows measured copies until their individual disappearance",
    arguments: ["visible", "offscreen", "timeout", "renamed", "unbound", "unknownRow", "sameRow",
      "otherOwner", "duplicate", "wrongWidth", "reused", "newProcess", "removed", "hidden", "primaryGap"])
  func settledReturnMirrors(_ scenario: String) throws {
    let visible = scenario != "offscreen"
    let frame = ItemFrame(x: visible ? 1190 : -920, y: 0, width: 24, height: 24)
    let boundary = ItemFrame(x: -600, y: 0, width: 1730, height: 24)
    let source = try #require(IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "10:0",
      processIdentifier: 10, bundleIdentifier: "example.timer", applicationName: "Fixture", role: "AXMenuBarItem",
      frame: frame, actions: ["AXPress"], metadata: .init(identifierCandidate: "original"),
      observedOrder: 0, isOnscreen: visible, statusWindowIdentifier: 10)]).first)
    let repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden", clippedReturnOrder: 0)
    #expect(repair.waitingWindow == nil)
    if scenario == "hidden" {
      #expect(repair.returnWindow == nil)
      return
    }
    var settled = try #require(repair.returnWindow)
    let row = ItemFrame(x: 0, y: 0, width: 1728, height: 24)
    let primary = StatusWindowState(processIdentifier: 10, windowIdentifier: 10, frame: frame,
      isOnscreen: visible, menuBarRow: visible ? row : nil)
    let other = ItemFrame(x: 0, y: scenario == "sameRow" ? 0 : -1080, width: 1728, height: 24)
    let copy = StatusWindowState(processIdentifier: scenario == "otherOwner" ? 11 : 10, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: other.y, width: scenario == "wrongWidth" ? 30 : 24, height: 24),
      isOnscreen: true, menuBarRow: scenario == "unknownRow" ? nil : other)
    let windows = scenario == "duplicate" ? [primary, copy, copy] : [primary, copy]
    settled.observe(scenario == "unbound" ? nil : source, boundary: boundary,
      windows: windows, complete: scenario != "timeout")
    if scenario == "timeout" || scenario == "reused" {
      settled.observe(source, boundary: boundary, windows: [primary], complete: scenario != "timeout")
    }
    settled.observe(nil, boundary: boundary, windows: scenario == "removed" ? [] : [copy], complete: true)
    let remaining = ["visible", "offscreen", "timeout", "renamed", "newProcess", "primaryGap"].contains(scenario)
    #expect(settled.isPresent(in: [copy]) == remaining)
    #expect(settled.matches(source) == remaining)
    if scenario == "primaryGap" {
      settled.observe(source, boundary: boundary, windows: [primary], complete: true)
      #expect(settled.matches(source))
      #expect(!settled.isPresent(in: [copy]))
      return
    }
    let next = try #require(IdentityAssessor().classify([item(pid: scenario == "newProcess" ? 11 : 10,
      identifier: scenario == "renamed" ? "other" : "original", window: 12)]).first)
    #expect(settled.matches(next) == (remaining && scenario != "newProcess"))
    #expect(!repair.matches(next))
  }

  @Test("A recreated Menu Bar window keeps its wait across AX gaps without an interrupted return slot",
    arguments: ["original", "rename", "mirrored", "rotate", "switch", "changed", "different", "otherPID",
      "unmeasured", "noWait", "hidden", "clipped"])
  func ordinaryMirrorWait(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(identifier: "primary", window: 10)]).first)
    let deadline = Date(timeIntervalSince1970: 107)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden",
      clippedReturnOrder: scenario == "clipped" ? 0 : nil,
      awaitingVisibilityUntil: scenario == "noWait" ? nil : deadline)
    let copy = StatusWindowState(processIdentifier: 10, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: -1080, width: 24, height: 24), isOnscreen: true)
    repair.observeReturnWindows(mirrors: [12], in: [copy])
    let pid: Int32 = scenario == "otherPID" ? 11 : 10
    let id: UInt32 = ["original", "rename", "mirrored"].contains(scenario) ? 10 : scenario == "rotate" ? 12 : 14
    let name = ["rename", "changed"].contains(scenario) ? "other" : "primary"
    let current = try #require(IdentityAssessor().classify([item(pid: pid, identifier: name, window: id)]).first)
    let mirrors: Set<UInt32> = switch scenario {
    case "mirrored", "different", "rotate", "clipped": [16]
    case "unmeasured", "original": []
    default: [12]
    }
    let linked = ["original", "rename", "mirrored", "rotate", "switch", "changed"].contains(scenario)
    #expect(repair.retainsReturn(for: current, mirrors: mirrors) == (linked || scenario == "clipped"))
    #expect(repair.blocksRebinding(to: current, mirrors: mirrors)
      == ["original", "rename", "mirrored", "changed"].contains(scenario))
    if linked {
      #expect(repair.waitingWindow?.isPresent(in: [copy]) == true)
      #expect(repair.awaitingVisibilityUntil == deadline)
      #expect(!repair.canAttempt(now: deadline))
    }
  }

  @Test("A delayed Menu Bar return reuses the mirror deadline only before the first attempt",
    arguments: ["gap", "renamed", "uninterrupted", "attempted", "hidden"])
  func delayedOrdinaryReturn(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(identifier: "primary", window: 10)]).first)
    let deadline = Date(timeIntervalSince1970: 107)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden",
      awaitingVisibilityUntil: deadline)
    repair.confirmVisibility()
    if scenario == "attempted" {
      let attempted = repair.takeAttempt(now: deadline.addingTimeInterval(-2))
      #expect(attempted)
    }
    var current: ClassifiedSourceItem?
    if scenario == "uninterrupted" { current = source }
    if scenario == "renamed" {
      current = IdentityAssessor().classify([item(identifier: "other", window: 10)])[0]
    }
    let resumed = repair.resumeDeferredReturn(for: current, boundary: nil, windows: nil)
    #expect(resumed == ["gap", "renamed"].contains(scenario))
    #expect(repair.awaitingVisibilityUntil == (resumed ? deadline : nil))
    #expect(repair.canAttempt(now: deadline.addingTimeInterval(10)) == !resumed)
  }

  @Test("A delayed clipped return keeps the current mirror deadline until a drag is posted",
    arguments: ["gap", "renamed", "uninterrupted", "cancelled", "posted", "retryGap", "retryCancelled",
      "retryPosted", "noWait", "reordered"])
  func delayedClippedReturn(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(identifier: "primary", window: 10)]).first)
    let deadline = Date(timeIntervalSince1970: 107)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: false, clippedReturnOrder: 1)
    let retry = scenario.hasPrefix("retry")
    if retry {
      let started = repair.takeAttempt(now: deadline.addingTimeInterval(-9))
      #expect(started)
      repair.cancelAttempt(for: source, displayChanged: true, dragStarted: true)
    }
    if scenario != "noWait" {
      repair.awaitingVisibilityUntil = deadline
      repair.confirmVisibility()
    }
    if scenario == "reordered" { repair.clippedReturnOrder = 0 }
    let posted = scenario == "posted" || scenario == "retryPosted"
    if posted || scenario == "cancelled" || scenario == "retryCancelled" {
      let started = repair.takeAttempt(now: deadline.addingTimeInterval(-2))
      #expect(started)
      repair.cancelAttempt(for: source, displayChanged: true, dragStarted: posted)
    }
    let renamed = try #require(IdentityAssessor().classify([item(identifier: "other", window: 10)]).first)
    let current = scenario == "renamed" ? renamed : scenario == "uninterrupted" ? source : nil
    let deferred = !posted && scenario != "noWait"
    #expect(repair.blocksRebinding(to: renamed) == deferred)
    let resumed = repair.resumeDeferredReturn(for: current, boundary: nil, windows: nil)
    #expect(resumed == (deferred && scenario != "uninterrupted"))
    #expect(repair.awaitingVisibilityUntil == (resumed ? deadline : nil))
    #expect(repair.canAttempt(now: deadline.addingTimeInterval(10)) == !resumed)
    #expect(repair.attempts == (retry ? 1 : 0) + (posted ? 1 : 0))
    #expect(repair.clippedReturnOrder == (scenario == "reordered" ? 0 : 1))
  }

  @Test("A new process can inherit a clipped slot only after the previous measured windows disappear",
    arguments: ["reused", "newID", "samePID", "survivor", "absent", "unmeasured", "duplicate",
      "otherKey", "wrongPID", "mirror", "ordinary", "noWait"], [false, true])
  func replaceWaitingOwner(_ scenario: String, _ verified: Bool) throws {
    let frame = ItemFrame(x: -920, y: 0, width: 24, height: 24)
    let boundary = ItemFrame(x: -600, y: 0, width: 1730, height: 24)
    let source = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    let now = Date(timeIntervalSince1970: 100), deadline = now.addingTimeInterval(7)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: false,
      clippedReturnOrder: scenario == "ordinary" ? nil : 1)
    let started = repair.takeAttempt(now: now)
    #expect(started)
    repair.cancelAttempt(for: source, displayChanged: true, dragStarted: true)
    func copy(_ pid: Int32, measured: Bool = true) -> StatusWindowState {
      StatusWindowState(processIdentifier: pid, windowIdentifier: 12,
        frame: ItemFrame(x: 1300, y: -1080, width: 24, height: 24), isOnscreen: true,
        menuBarRow: measured ? ItemFrame(x: 0, y: -1080, width: 1728, height: 24) : nil)
    }
    repair.observeReturnWindows(mirrors: [12], in: [copy(10)])
    if scenario != "noWait" {
      repair.awaitingVisibilityUntil = deadline
      if verified { repair.confirmVisibility() }
    }
    let pid: Int32 = scenario == "samePID" ? 10 : 20
    let id: UInt32 = scenario == "newID" ? 21 : 10
    let next = try #require(IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "\(pid):0",
      processIdentifier: pid, bundleIdentifier: scenario == "otherKey" ? "example.other" : "example.timer",
      applicationName: "Fixture", role: "AXMenuBarItem", frame: frame, actions: ["AXPress"],
      metadata: .init(identifierCandidate: "next"), observedOrder: 0, isOnscreen: false,
      statusWindowIdentifier: id)]).first)
    let primary = StatusWindowState(processIdentifier: scenario == "wrongPID" ? 30 : pid,
      windowIdentifier: id, frame: frame, isOnscreen: false)
    var windows = [primary]
    if scenario == "duplicate" { windows.append(primary) }
    if scenario == "survivor" { windows.append(copy(10)) }
    if scenario == "mirror" || scenario == "unmeasured" { windows.append(copy(pid, measured: scenario == "mirror")) }
    let before = repair.waitingWindow
    let replaced = repair.replaceWaitingOwner(with: next, boundary: boundary, windows: scenario == "absent" ? nil : windows)
    #expect(replaced == ["reused", "newID", "mirror"].contains(scenario))
    #expect(repair.attempts == 1 && repair.notBefore == now.addingTimeInterval(3))
    #expect(repair.clippedReturnOrder == (scenario == "ordinary" ? nil : 1))
    if replaced {
      #expect(repair.matches(next) && repair.lastAttempt == nil)
      #expect(repair.waitingWindow == nil && repair.verifiedVisibilityDeadline == nil)
      #expect(repair.returnWindowIDs.isEmpty && !repair.canAttempt(now: now))
    } else {
      #expect(repair.matches(source))
      #expect(repair.waitingWindow?.ids == before?.ids)
      #expect(repair.waitingWindow?.pid == before?.pid)
    }
  }

  @Test("An active wait blocks a changed AX identity linked by a measured copy",
    arguments: ["changed", "anonymous", "lostIdentifier", "stable", "newProcess", "newCopy",
      "missingRow", "hidden", "noWait", "priorWindow"])
  func activePrimaryHandoff(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([
      item(identifier: scenario == "anonymous" ? nil : "original", window: 10)
    ]).first)
    let deadline = scenario == "noWait" ? nil : Date(timeIntervalSince1970: 107)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden",
      clippedReturnOrder: 0, awaitingVisibilityUntil: deadline)
    let pid: Int32 = scenario == "newProcess" ? 11 : 10
    let row = ItemFrame(x: 0, y: -1080, width: 1728, height: 24)
    let mirror = StatusWindowState(processIdentifier: pid, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: row.y, width: 24, height: 24), isOnscreen: true,
      menuBarRow: scenario == "missingRow" ? nil : row)
    let old = StatusWindowState(processIdentifier: 10, windowIdentifier: 12, frame: mirror.frame,
      isOnscreen: true, menuBarRow: row)
    if scenario != "newCopy" { repair.observeReturnWindows(mirrors: [12], in: [old]) }
    let id: UInt32 = scenario == "priorWindow" ? 10 : 14
    let frame = ItemFrame(x: -920, y: 0, width: 24, height: 24)
    let name = scenario == "lostIdentifier" ? nil : scenario == "stable" ? "original" : "other"
    let current = try #require(IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "new",
      processIdentifier: pid, bundleIdentifier: "example.timer", applicationName: "Fixture", role: "AXMenuBarItem",
      frame: frame, actions: ["AXPress"], metadata: .init(identifierCandidate: name),
      observedOrder: 0, isOnscreen: false, statusWindowIdentifier: id)]).first)
    let primary = StatusWindowState(processIdentifier: pid, windowIdentifier: id, frame: frame, isOnscreen: false)
    let boundary = ItemFrame(x: -600, y: 0, width: 1730, height: 24)
    let mirrors = AppModel.returnMirrorIDs(current, boundary: boundary, windows: [primary, mirror])
    #expect(mirrors == (scenario == "missingRow" ? [] : [12]))
    #expect(repair.blocksRebinding(to: current, mirrors: mirrors)
      == ["changed", "anonymous", "lostIdentifier", "priorWindow"].contains(scenario))
    #expect(repair.awaitingVisibilityUntil == deadline)
    #expect(!repair.matches(current))
  }

  @Test("A new AX primary can inherit a settled veto only through a known measured copy",
    arguments: ["visible", "clipped", "timeout", "newProcess", "sibling", "protected", "newCopy",
      "otherProcess", "sameRow", "unknownRow", "duplicate", "wrongWidth", "absent"])
  func settledPrimaryHandoff(_ scenario: String) throws {
    let original = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    var settled = try #require(AppModel.ReturnWindow(original, mirrors: [12]))
    let boundary = ItemFrame(x: -600, y: 0, width: 1730, height: 24)
    let visible = scenario != "clipped"
    let pid: Int32 = scenario == "newProcess" ? 11 : 10
    let frame = ItemFrame(x: visible ? 1190 : -920, y: 0, width: 24, height: 24)
    var observations = [RawSourceItemObservation(runtimeID: "new", processIdentifier: pid,
      bundleIdentifier: "example.timer", applicationName: "Fixture",
      role: scenario == "protected" ? "UnverifiedStatusWindow" : "AXMenuBarItem",
      frame: frame, actions: ["AXPress"], metadata: .init(identifierCandidate: "primary"),
      observedOrder: 0, isOnscreen: visible, statusWindowIdentifier: 14)]
    if scenario == "sibling" { observations.append(item(index: 1, identifier: "other", window: 16)) }
    let next = try #require(IdentityAssessor().classify(observations).first)
    let row = ItemFrame(x: 0, y: 0, width: 1728, height: 24)
    let active = StatusWindowState(processIdentifier: pid, windowIdentifier: 14, frame: frame,
      isOnscreen: visible, menuBarRow: visible ? row : nil)
    let other = ItemFrame(x: 0, y: scenario == "sameRow" ? 0 : -1080, width: 1728, height: 24)
    let copy = StatusWindowState(processIdentifier: scenario == "otherProcess" ? 11 : 10,
      windowIdentifier: scenario == "newCopy" ? 13 : 12,
      frame: ItemFrame(x: 1300, y: other.y, width: scenario == "wrongWidth" ? 30 : 24, height: 24),
      isOnscreen: true, menuBarRow: scenario == "unknownRow" ? nil : other)
    if scenario == "absent" { settled.observe(nil, boundary: boundary, windows: [], complete: true) }
    let windows = scenario == "duplicate" ? [active, copy, copy] : [active, copy]
    settled.observe(next, boundary: boundary, windows: windows, complete: scenario != "timeout")
    let linked = ["visible", "clipped", "timeout"].contains(scenario)
    #expect(settled.matches(next) == linked)
    if linked { #expect(settled.matches(original) == (scenario == "timeout")) }
    settled.observe(nil, boundary: boundary, windows: [active], complete: true)
    #expect(settled.isPresent(in: [active]) == linked)
  }

  @Test("A verified Menu Bar landing protects the window that arrived, even in a skipped slot",
    arguments: ["original", "copy", "newWindow", "relaunch", "skipped", "ordinary", "unrelated",
      "duplicate", "hidden", "protected", "missing", "noWindow", "otherKey"])
  func visibleReturnLanding(_ scenario: String) throws {
    let key = "example.timer"
    let original = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    var repair = AppModel.HiddenSourceRepair(source: original, toHidden: scenario == "hidden",
      clippedReturnOrder: scenario == "ordinary" ? nil : 0)
    let mirror = StatusWindowState(processIdentifier: 10, windowIdentifier: 12,
      frame: ItemFrame(x: 1300, y: -1080, width: 24, height: 24), isOnscreen: true)
    repair.observeReturnWindows(mirrors: [12], in: [mirror])
    let pid: Int32 = scenario == "relaunch" || scenario == "skipped" ? 22 : 10
    let id: UInt32 = scenario == "copy" ? 12 : ["newWindow", "ordinary"].contains(scenario) ? 14 : 10
    let current = try #require(IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "current",
      processIdentifier: pid, bundleIdentifier: scenario == "otherKey" ? "example.other" : key,
      applicationName: "Fixture", role: "AXMenuBarItem", frame: ItemFrame(x: 1190, y: 0, width: 24, height: 24),
      actions: ["AXPress"], metadata: .init(identifierCandidate: "current"), observedOrder: 0,
      isOnscreen: true, statusWindowIdentifier: scenario == "noWindow" ? nil : id)]).first)
    var items = [current]
    if scenario == "duplicate" { items.append(current) }
    if scenario == "missing" { items = [] }
    if scenario == "protected" {
      items = [.init(observation: current.observation, identity: current.identity,
        manageability: .protected)]
    }
    let landing = AppModel.visibleReturnLanding(key, inventory: InventoryIndex(items),
      repair: ["skipped", "unrelated"].contains(scenario) ? nil : repair, skipped: scenario == "skipped")
    if !["original", "copy", "newWindow", "relaunch", "skipped", "ordinary"].contains(scenario) {
      #expect(landing == nil)
      return
    }
    let settled = try #require(landing)
    #expect(settled.matches(current))
    let continuous = scenario == "original" || scenario == "copy"
    #expect(settled.matches(original) == continuous)
    #expect(settled.isPresent(in: [mirror]) == continuous)
  }

  @Test("A surviving Menu Bar landing blocks a competing return until a confirmed exit",
    arguments: ["overlap", "sameProcess", "copy", "reusedID", "gone", "timeout", "lateWindow",
      "lateCopy", "noPending", "hidden", "interrupted"])
  func overlappingMenuBarReturn(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(window: 12)]).first)
    var settled = try #require(AppModel.ReturnWindow(source, mirrors: [212]))
    let pid: Int32 = scenario == "sameProcess" ? 10 : 20
    let id: UInt32 = scenario == "reusedID" ? 12 : 112
    let other = try #require(IdentityAssessor().classify([item(pid: pid, window: id)]).first)
    var pending: AppModel.HiddenSourceRepair? = scenario == "noPending" ? nil :
      .init(source: other, toHidden: scenario == "hidden", clippedReturnOrder: scenario == "interrupted" ? 0 : nil)
    let boundary = ItemFrame(x: -600, y: 0, width: 1730, height: 24)
    let rival = StatusWindowState(processIdentifier: pid, windowIdentifier: id,
      frame: ItemFrame(x: -855, y: 0, width: 24, height: 24), isOnscreen: false)
    let copy = scenario == "copy" || scenario == "lateCopy"
    let original = StatusWindowState(processIdentifier: 10, windowIdentifier: copy ? 212 : 12,
      frame: ItemFrame(x: -890, y: copy ? -1080 : 0, width: 24, height: 24), isOnscreen: false)
    let absent = ["gone", "reusedID", "timeout"].contains(scenario)
    if scenario.hasPrefix("late") {
      settled.observe(other, boundary: boundary, windows: [rival], complete: false)
      #expect(!settled.blocksNewReturn(in: [rival], pending: &pending))
      #expect(pending != nil)
    }
    let windows = absent ? [rival] : [rival, original]
    settled.observe(other, boundary: boundary, windows: windows, complete: scenario != "timeout")
    let blocked = settled.blocksNewReturn(in: windows, pending: &pending)
    #expect(blocked == !absent)
    #expect(!settled.matches(other))
    #expect(settled.matches(source) == (!absent || scenario == "timeout"))
    let preserved = absent || scenario == "hidden" || scenario == "interrupted"
    #expect((pending != nil) == preserved)
  }

  @Test("A blocked Menu Bar replacement needs the same continuous binding on exit",
    arguments: ["unchanged", "anonymous", "sameProcess", "renamed", "renameBack", "identifierLost",
      "visible", "missing", "differentWindow", "differentPID", "newArrival", "original", "mirror", "manual"])
  func blockedMenuBarReplacement(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(window: 12)]).first)
    var settled = try #require(AppModel.ReturnWindow(source, mirrors: [212]))
    let now = Date(timeIntervalSince1970: 100)
    let pid: Int32 = scenario == "sameProcess" ? 10 : 20
    let name = scenario == "anonymous" ? nil : "primary"
    let rival = try #require(IdentityAssessor().classify([item(pid: pid, identifier: name, window: 112)]).first)
    settled.trackReplacement(rival, returning: scenario != "manual", now: now)
    if scenario == "manual" {
      #expect(settled.blocked == nil)
      return
    }
    #expect(settled.blocked?.deadline == now.addingTimeInterval(7))
    let original = scenario == "original" || scenario == "mirror"
    let newPID: Int32 = original ? 10 : scenario == "differentPID" ? 30 : pid
    let newID: UInt32 = original ? (scenario == "original" ? 12 : 212)
      : ["differentWindow", "newArrival"].contains(scenario) ? 312 : 112
    let identifier = scenario == "identifierLost" ? nil : scenario.hasPrefix("rename") ? "other" : name
    let current = try #require(IdentityAssessor().classify([
      item(pid: newPID, identifier: identifier, window: newID)
    ]).first)
    // Only the offscreen candidate is passed through. A visible landing
    // followed by a manual move cannot resume the superseded request.
    let absent = scenario == "visible" || scenario == "missing"
    settled.trackReplacement(absent ? nil : current, returning: scenario == "newArrival" || original,
      now: now.addingTimeInterval(2))
    if scenario == "renameBack" || scenario == "visible" {
      settled.trackReplacement(rival, returning: false, now: now.addingTimeInterval(3))
    }
    if absent || original || scenario == "differentWindow" || scenario == "differentPID" {
      #expect(settled.blocked == nil)
    } else if scenario.hasPrefix("rename") || scenario == "identifierLost" {
      #expect(settled.blocked?.id == 112)
      #expect(settled.blocked?.deadline == nil)
    } else {
      #expect(settled.blocked?.id == newID)
      #expect(settled.blocked?.deadline == now.addingTimeInterval(scenario == "newArrival" ? 9 : 7))
    }
  }

  @Test("A delayed Menu Bar replacement still needs one binding in the drag inventory",
    arguments: ["single", "sameRow", "otherRow", "rival", "otherBundle", "renamed", "unbound",
      "missing", "reused", "protected", "ordinary", "clipped"])
  func delayedReplacementBinding(_ scenario: String) {
    let frame = ItemFrame(x: -855, y: 0, width: 24, height: 24)
    func source(_ scenario: String) -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "timer", processIdentifier: 10,
        bundleIdentifier: "example.timer", applicationName: nil,
        role: scenario == "protected" ? "UnverifiedStatusWindow" : "AXMenuBarItem", frame: frame,
        actions: ["AXPress"], metadata: .init(identifierCandidate: scenario == "renamed" ? "new" : "primary"),
        observedOrder: 0, isOnscreen: false, statusWindowIdentifier: 12)])[0]
    }
    let replacement = !["ordinary", "clipped"].contains(scenario)
    var repair = AppModel.HiddenSourceRepair(source: source("single"), toHidden: false,
      replacesLanding: replacement, clippedReturnOrder: scenario == "clipped" ? 0 : nil,
      awaitingVisibilityUntil: Date(timeIntervalSince1970: 107))
    repair.confirmVisibility()
    let started = repair.takeAttempt(now: Date(timeIntervalSince1970: 102))
    #expect(started)
    var observed = [source(scenario)]
    var windows = [StatusWindowState(processIdentifier: scenario == "reused" ? 20 : 10,
      windowIdentifier: 12, frame: frame, isOnscreen: false)]
    if scenario == "missing" { observed = [] }
    if ["sameRow", "otherRow", "ordinary", "clipped"].contains(scenario) {
      windows.append(.init(processIdentifier: 10, windowIdentifier: 112,
        frame: ItemFrame(x: -819, y: scenario == "sameRow" ? 0 : -1117, width: 24, height: 24), isOnscreen: false))
    }
    if scenario == "rival" || scenario == "otherBundle" {
      observed += IdentityAssessor().classify([item(bundle: scenario == "rival" ? "example.timer" : "example.other",
        pid: 20, window: 112)])
    }
    let allowed = repair.acceptsDragInventory(observed, windows: scenario == "unbound" ? nil : windows)
    #expect(allowed == ["single", "otherBundle", "ordinary", "clipped"].contains(scenario))
  }

  @Test("An ordinary return preserves the earlier neighbours of a skipped insertion",
    arguments: ["ordinary", "ownSlot", "interrupted", "noSkip", "hidden", "offline", "reordered",
      "conflict", "left", "anotherSlot", "forgotten", "moved", "replacement", "editedReplacement"])
  func relaunchedBeforeSkippedReturn(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(bundle: "right", window: 12)]).first)
    let replacement = scenario == "replacement" || scenario == "editedReplacement"
    let repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden",
      replacesLanding: replacement, clippedReturnOrder: scenario == "interrupted" ? 0 : nil)
    var keys = ["left", "middle", "right", "end"]
    if scenario == "reordered" || scenario == "editedReplacement" { keys = ["left", "right", "middle", "end"] }
    if scenario == "left" { keys = ["middle", "right", "left", "end"] }
    if scenario == "forgotten" { keys.removeFirst() }
    let layout = SavedLayout(items: keys.map {
      SavedItem(id: $0, placement: scenario == "moved" && $0 == "left" ? .dropdown : .menuBar)
    })
    var slots = ["middle": AppModel.ClippedSlot(order: 1, predecessors: ["left"])]
    if scenario == "noSkip" || replacement { slots.removeAll() }
    if scenario == "ownSlot" { slots["right"] = .init(order: 0, predecessors: ["left", "middle"]) }
    if scenario == "conflict" { slots["middle"]?.predecessors.insert("right") }
    if scenario == "anotherSlot" { slots["end"] = .init(order: 0, predecessors: ["right","middle"]) }
    let key = scenario == "offline" ? "missing" : "right"
    let peers = AppModel.returnPredecessors(for: key, repair: repair, slots: slots, layout: layout)
    if scenario == "ownSlot" || scenario == "replacement" { #expect(peers == ["left", "middle"]) }
    else if scenario == "ordinary" || scenario == "anotherSlot" || scenario == "editedReplacement" {
      #expect(peers == ["left"])
    }
    else { #expect(peers == nil) }
  }

  @Test("An offline arrival respects a scoped Menu Bar edit while either skipped slot is outstanding",
    arguments: ["before", "between", "after", "firstLanded", "lastLanded", "skippedAgain", "unrelated",
      "forgotten", "hiddenPeer", "notEdited", "finished"])
  func editedClippedNeighbours(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(bundle: "extra", window: 16)]).first)
    let repair = AppModel.HiddenSourceRepair(source: source, toHidden: false)
    var lane = ["pinned", "first", "last", "extra", "left"]
    if scenario == "before" || scenario == "notEdited" { lane = ["pinned", "extra", "first", "last", "left"] }
    if scenario == "between" || scenario == "firstLanded" { lane = ["pinned", "first", "extra", "last", "left"] }
    let edited = scenario == "notEdited" ? Set<String>() : Set(lane)
    if scenario == "unrelated" { lane.insert("new", at: 0) }
    if scenario == "forgotten" { lane.removeAll { $0 == "first" } }
    let layout = SavedLayout(items: lane.map {
      SavedItem(id: $0, placement: scenario == "hiddenPeer" && $0 == "first" ? .alwaysHidden : .menuBar)
    })
    var slots = [String: AppModel.ClippedSlot]()
    for (index, key) in ["last", "first"].enumerated() where lane.contains(key) {
      let peers = Set(lane.prefix { $0 != key }).intersection(edited)
      slots[key] = .init(order: index, predecessors: peers, reorderedKeys: edited)
    }
    if ["firstLanded", "hiddenPeer"].contains(scenario) { slots.removeValue(forKey: "first") }
    if scenario == "lastLanded" { slots.removeValue(forKey: "last") }
    if scenario == "finished" { slots.removeAll() }
    if scenario == "skippedAgain" {
      slots["first"] = repair.skipping(order: 0, predecessors: [], prior: slots["first"])
      slots.removeValue(forKey: "last")
    }
    let peers = AppModel.returnPredecessors(for: "extra", repair: repair, slots: slots, layout: layout)
    switch scenario {
    case "before": #expect(peers == ["pinned"])
    case "between", "firstLanded": #expect(peers == ["pinned", "first"])
    case "forgotten", "hiddenPeer": #expect(peers == ["pinned", "last"])
    case "notEdited", "finished": #expect(peers == nil)
    default: #expect(peers == ["pinned", "first", "last"])
    }
  }

  @Test("The last edited slot can land before another pending Menu Bar return",
    arguments: ["before", "after", "undo", "forgotten", "hiddenPeer", "newPeer", "unrelated", "notEdited",
      "late", "hidden", "interrupted", "replacement", "cooldown"])
  func pendingEditedReturn(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(bundle: "extra", window: 16)]).first)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario == "hidden",
      replacesLanding: scenario == "replacement", clippedReturnOrder: scenario == "interrupted" ? 0 : nil)
    let now = Date(timeIntervalSince1970: 100)
    if scenario == "cooldown" {
      let started = repair.takeAttempt(now: now)
      #expect(started)
    }
    var order = ["pinned", "last", "extra", "left"]
    var eligible = Set(order)
    if scenario == "notEdited" { eligible.removeAll() }
    if scenario == "unrelated" { eligible.remove("extra") }
    var slots = ["last": AppModel.ClippedSlot(order: 0, predecessors: ["pinned"], reorderedKeys: eligible)]
    var repairs = scenario == "late" ? [:] : ["extra": repair]
    AppModel.noteLandedReturns(["last", "pinned"], repairs: &repairs, slots: &slots)
    #expect(slots.isEmpty)
    if scenario == "late" { repairs["extra"] = repair }
    let pending = try #require(repairs["extra"])
    #expect(pending.attempts == repair.attempts)
    #expect(pending.notBefore == repair.notBefore)
    #expect(pending.clippedReturnOrder == repair.clippedReturnOrder)
    if scenario == "before" { order.swapAt(1, 2) }
    if scenario == "undo" { order.swapAt(0, 3) }
    if scenario == "forgotten" { order.removeAll { $0 == "last" } }
    if scenario == "newPeer" || scenario == "replacement" { order.insert("other", at: 1) }
    let layout = SavedLayout(items: order.map {
      SavedItem(id: $0, placement: scenario == "hiddenPeer" && $0 == "last" ? .dropdown : .menuBar)
    })
    let peers = AppModel.returnPredecessors(for: "extra", repair: pending, slots: slots, layout: layout)
    switch scenario {
    case "before", "forgotten", "hiddenPeer": #expect(peers == ["pinned"])
    case "undo": #expect(peers == ["left", "last"])
    case "unrelated", "notEdited", "late", "hidden", "interrupted": #expect(peers == nil)
    case "replacement": #expect(peers == ["pinned", "last", "other"])
    default: #expect(peers == ["pinned", "last"])
    }
  }

  @Test("An early visible neighbour fixes the destination of later clipped returns",
    arguments: ["left", "middle", "right", "existing"])
  func earlyClippedReturn(_ scenario: String) throws {
    let keys = ["right", "middle", "left"]
    var repairs = [String: AppModel.HiddenSourceRepair]()
    for (index, key) in keys.enumerated() {
      let source = try #require(IdentityAssessor().classify([item(bundle: key, window: UInt32(10 + index))]).first)
      repairs[key] = .init(source: source, toHidden: false, clippedReturnOrder: index)
    }
    var slots = [String: AppModel.ClippedSlot]()
    if scenario == "existing" {
      slots["right"] = .init(order: 0, predecessors: ["pinned"], attempts: 2)
    }
    let landed = scenario == "existing" ? "left" : scenario
    AppModel.noteLandedReturns([landed, "pinned"], repairs: &repairs, slots: &slots)
    #expect(slots[landed] == nil)
    #expect(slots.count == keys.firstIndex(of: landed))
    if scenario == "existing" {
      #expect(slots["right"]?.predecessors == ["pinned"])
      #expect(slots["right"]?.attempts == 2)
    } else if landed != "right" {
      #expect(slots["right"]?.predecessors == ["left", "middle"])
    }
    if landed == "left" { #expect(slots["middle"]?.predecessors == ["left"]) }
  }

  @Test("Display cancellation before a drag preserves a returned source’s remaining attempts",
    arguments: ["idle", "menuBar", "posted", "otherWindow", "otherPID", "unrelatedCancellation"])
  func cancelledRepairBeforeDrag(_ scenario: String) throws {
    let source = try #require(IdentityAssessor().classify([item(window: 10)]).first)
    let current = try #require(IdentityAssessor().classify([
      item(pid: scenario == "otherPID" ? 20 : 10, window: scenario == "otherWindow" ? 11 : 10)
    ]).first)
    let now = Date(timeIntervalSince1970: 100)
    var repair = AppModel.HiddenSourceRepair(source: source, toHidden: scenario != "menuBar")
    // Two actual refusals leave one chance. Several display callbacks
    // before posting must neither consume it nor reset those refusals.
    for offset in [0.0, 3.0] {
      let attempted = repair.takeAttempt(now: now.addingTimeInterval(offset))
      #expect(attempted)
    }
    let retry = scenario == "idle" || scenario == "menuBar"
    for index in 0..<(retry ? 4 : 1) {
      let start = now.addingTimeInterval(Double(6 + 3 * index))
      let started = repair.takeAttempt(now: start)
      #expect(started)
      repair.cancelAttempt(for: current, displayChanged: scenario != "unrelatedCancellation",
        dragStarted: scenario == "posted")
      #expect(repair.attempts == (retry ? 2 : 3))
      #expect(!repair.canAttempt(now: start.addingTimeInterval(2.99)))
      #expect(repair.canAttempt(now: start.addingTimeInterval(3)) == retry)
    }
    let settled = repair.takeAttempt(now: now.addingTimeInterval(30))
    #expect(settled == retry)
    #expect(repair.exhausted)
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

  @Test("A window-only gap cannot let one surviving sibling inherit a hidden singleton",
    arguments: [false, true])
  func unverifiedSiblingSurvival(named: Bool) {
    let owner = "example.pair"
    let first = item(bundle: owner, pid: 40, identifier: named ? "first" : nil, window: 10)
    let second = item(bundle: owner, pid: 41, identifier: named ? "second" : nil, window: 11)
    let windows = [first, second].map { source in
      RawSourceItemObservation(runtimeID: "\(source.processIdentifier):window:0",
        processIdentifier: source.processIdentifier, bundleIdentifier: owner, applicationName: nil,
        role: "UnverifiedStatusWindow", frame: source.frame, actions: [], metadata: LiveAccessibilityMetadata(),
        observedOrder: source.observedOrder, isOnscreen: true, statusWindowIdentifier: source.statusWindowIdentifier)
    }
    let assessor = IdentityAssessor()
    let pair = assessor.classify([first, second])
    let survivor = assessor.classify([second])
    for fallback in [[windows[1]], windows] {
      let gap = assessor.classify(fallback)
      let missing = AppModel.keyedChanges(from: pair, to: gap)
      let returned = AppModel.keyedChanges(from: gap, to: survivor)
      #expect(!AppModel.inventoryRequiresReview(missing, hidden: ["example.other"]))
      // The next poll sees a normal singleton return. Review must intervene
      // while the previous pair is still known.
      #expect(AppModel.inventoryRequiresReview(missing, hidden: [owner]))
      #expect(AppModel.returnedHiddenKeys(missing + returned, hidden: [owner]).isEmpty)
    }
  }

  @Test("Only a surviving AX group can block a singleton after an offscreen gap",
    arguments: ["same", "overlap", "relaunch", "intact", "visible"])
  func offscreenSiblingGap(_ scenario: String) {
    let owner = "example.pair"
    let assessor = IdentityAssessor()
    let first = item(bundle: owner, pid: 40, identifier: "first", window: 10)
    let second = item(bundle: owner, pid: 41, identifier: "second", window: 11)
    let pair = assessor.classify([first, second])
    let hidden: Set<String> = scenario == "visible" ? ["example.other"] : [owner]
    let remaining = StatusWindowState(processIdentifier: 41, windowIdentifier: 11,
      frame: ItemFrame(x: -900, y: 0, width: 24, height: 24), isOnscreen: false)
    var history = AppModel.MissingSiblingGroups()
    let gap = AppModel.PreparedInventory(observed: [], statusWindows: [remaining],
      changes: AppModel.keyedChanges(from: pair, to: []), known: [owner], hidden: hidden)
    history.record(gap, previous: pair)
    #expect(!AppModel.inventoryRequiresReview(gap.changes, hidden: hidden))

    let restarted = scenario == "overlap" || scenario == "relaunch"
    let source = restarted ? item(bundle: owner, pid: 42, window: 12) : second
    let observations = scenario == "intact" ? [first, second] : [source]
    let current = assessor.classify(observations)
    var windows = observations.map { StatusWindowState(processIdentifier: $0.processIdentifier,
      windowIdentifier: $0.statusWindowIdentifier!, frame: $0.frame!, isOnscreen: true) }
    if scenario == "overlap" { windows.append(remaining) }
    let snapshot = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
      items: current, statusWindows: windows, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 1, inspectedApplicationCount: 2, sourceItemCount: current.count))
    let changes = AppModel.keyedChanges(from: [], to: current, survivingGroups: history.possibleSurvivors(in: snapshot))
    let review = scenario == "same" || scenario == "overlap"
    #expect(AppModel.inventoryRequiresReview(changes, hidden: hidden) == review)
    #expect(changes.contains { AppModel.rebindsProcess($0, hidden: hidden) } == (scenario == "relaunch"))
    #expect(AppModel.returnedHiddenKeys(changes, hidden: hidden) == (scenario == "relaunch" ? [owner] : []))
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
    let controls = StatusBarFixture()
    defer { controls.close() }
    let model = AppModel(native: controls.native, store: nil)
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
