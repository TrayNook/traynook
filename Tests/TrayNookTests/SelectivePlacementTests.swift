import CoreGraphics
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Selective Menu Bar placement")
@MainActor
struct SelectivePlacementTests {
  private let safe = ItemFrame(x: 900, y: 0, width: 540, height: 24)
  private let display = ItemFrame(x: 0, y: 0, width: 1440, height: 900)
  private let boundary = ItemFrame(x: -1560, y: 0, width: 2562, height: 24)

  @Test("An onscreen flag beyond the divider requires both AX and native bounds clear of every display")
  func offscreenCameraWindow() {
    let source = item("example.source", x: -1048, y: 6.5, window: 10)
    let divider = ItemFrame(x: -751, y: 7.5, width: 1922, height: 22)
    let window = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: -1047, y: 0, width: 34, height: 37), isOnscreen: true)
    let primary = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let external = CGRect(x: 1728, y: -356, width: 1920, height: 1080)
    func canReturn(_ displays: [CGRect]) -> Bool {
      NativeMenuBarController.isOffscreenReturn(source, boundary: divider, windows: [window], displays: displays)
    }
    #expect(canReturn([primary, external]))
    #expect(!canReturn([]))
    #expect(!canReturn([primary, CGRect(x: -1920, y: 0, width: 1920, height: 1080)]))
    #expect(!canReturn([primary, CGRect(x: -1014, y: 0, width: 1014, height: 1080)]))
  }

  @Test("An automatic Menu Bar return needs one offscreen AX binding beyond the active divider")
  func verifiesOffscreenReturn() {
    let source = item("example.source", x: -1600, onscreen: false, window: 10)
    func window(_ id: UInt32, pid: Int32 = 100, x: Double = -1600, visible: Bool = false) -> StatusWindowState {
      StatusWindowState(processIdentifier: pid, windowIdentifier: id,
        frame: ItemFrame(x: x, y: 0, width: 24, height: 24), isOnscreen: visible)
    }
    let bound = window(10)
    var reads = 0
    func displays() -> [CGRect] { reads += 1; return [] }
    // Evaluate outside #expect, which eagerly captures the autoclosure argument.
    let canReturn = NativeMenuBarController.isOffscreenReturn(source, boundary: boundary, windows: [bound],
      displays: displays())
    #expect(canReturn)
    #expect(reads == 0)
    #expect(!NativeMenuBarController.isOffscreenReturn(source, boundary: nil, windows: [bound]))
    for windows: [StatusWindowState]? in [nil, [], [bound, bound], [window(11)], [window(10, pid: 101)],
      [window(10, x: -1700)], [window(10, visible: true)], [bound, window(11, x: 2000, visible: true)]] {
      #expect(!NativeMenuBarController.isOffscreenReturn(source, boundary: boundary, windows: windows))
    }
    for other in [item("example.source", x: -1600, onscreen: false),
      item("example.source", x: -1600, window: 10),
      item("example.source", x: -1600, y: 24, onscreen: false, window: 10),
      item("example.source", x: -1570, onscreen: false, window: 10),
      item("com.apple.controlcenter", x: -1600, onscreen: false, window: 10)] {
      #expect(!NativeMenuBarController.isOffscreenReturn(other, boundary: boundary, windows: [bound]))
    }
  }

  @Test("A stale flag on an inactive mirror requires a unique copy left of a known row")
  func offscreenInactiveMirror() {
    let displays = [CGRect(x: 0, y: 0, width: 1728, height: 1117),
      CGRect(x: 1728, y: -356, width: 1920, height: 1080)]
    let source = item("example.source", x: 870, y: -356, onscreen: false, window: 10)
    let divider = ItemFrame(x: 1167, y: -355, width: 1922, height: 22)
    let active = StatusWindowState(processIdentifier: 100, windowIdentifier: 10,
      frame: ItemFrame(x: 871, y: -356, width: 34, height: 24), isOnscreen: false)
    func copy(_ x: Double, id: UInt32 = 11, y: Double = 0, width: Double = 34) -> StatusWindowState {
      StatusWindowState(processIdentifier: 100, windowIdentifier: id,
        frame: ItemFrame(x: x, y: y, width: width, height: 37), isOnscreen: true)
    }
    func eligible(_ copies: [StatusWindowState]) -> Bool {
      NativeMenuBarController.isOffscreenReturn(source, boundary: divider, windows: [active] + copies,
        displays: displays)
    }
    #expect(eligible([copy(-1047)]))
    #expect(!eligible([copy(-33)]))
    #expect(!eligible([copy(1200)]))
    #expect(!eligible([copy(4000)]))
    #expect(!eligible([copy(-1047, y: -900)]))
    #expect(!eligible([copy(-1047, width: 32)]))
    #expect(!eligible([copy(-1047), copy(-1100, id: 12)]))
    #expect(!eligible([copy(-1047, id: 10)]))
    func stillMatches(_ copies: [StatusWindowState]) -> Bool {
      let live: [NativeMenuBarController.StatusWindow] = copies.map {
        (.init(id: $0.windowIdentifier, pid: $0.processIdentifier, bundle: "example.source"), $0.frame, $0.isOnscreen)
      }
      return NativeMenuBarController.offscreenReturnStillMatches(source, boundary: divider,
        verified: [active, copy(-1047)], live: live, displays: displays)
    }
    #expect(stillMatches([active, copy(-1047)]))
    #expect(!stillMatches([copy(-1047)]))
    #expect(!stillMatches([active, copy(1200)]))
    #expect(!stillMatches([active, copy(-1047), copy(-1180, id: 12)]))
  }

  @Test("A returning source goes before the leftmost visible item, including protected system items")
  func choosesLeftmostVisibleSource() throws {
    let source = item("example.source", x: -1600)
    let system = item("com.apple.controlcenter", x: 1050)
    let app = item("example.visible", x: 1150)
    let candidates = [app, source, system]
    #expect(anchor(candidates, excluding: source)?.observation.runtimeID == system.observation.runtimeID)
    #expect(system.manageability == .protected)
  }

  @Test("A second process cannot share a singleton placement at posting",
    arguments: [false, true], [false, true])
  func conflictingDragWindow(recovered: Bool, visible: Bool) {
    typealias Window = NativeMenuBarController.StatusWindow
    let bundle = "example.source"
    let source: Window = (.init(id: 10, pid: 100, bundle: bundle),
      ItemFrame(x: 1180, y: 0, width: 24, height: 24), true)
    func conflicts(_ pid: Int32, _ owner: String?, key: String = bundle) -> Bool {
      let peer: Window = (.init(id: 11, pid: pid, bundle: owner),
        ItemFrame(x: visible ? 1190 : -1740, y: -900, width: 24, height: 24), visible)
      return NativeMenuBarController.hasConflictingDragWindow(source.binding, key: key,
        live: [peer, source], requireSingleWindow: recovered)
    }
    #expect(conflicts(200, bundle))
    #expect(conflicts(100, bundle) == recovered)
    #expect(conflicts(100, nil) == recovered)
    #expect(!conflicts(200, "example.other"))
    #expect(!conflicts(200, nil))
    #expect(!conflicts(200, bundle, key: "example.source#ax:timer"))
    #expect(!conflicts(200, bundle, key: "example.source#w1"))
  }

  @Test("A promotion rechecks its AX binding and source windows across displays before pressing",
    arguments: ["single", "stable", "unrelated", "new", "removed", "shift", "resize", "visible",
      "reused", "replacement", "rival", "previousRival", "ambiguous", "unbound", "missing"])
  func promotionSourceWindows(_ scenario: String) {
    typealias Window = NativeMenuBarController.StatusWindow
    let bundle = "example.source"
    let source: Window = (.init(id: 10, pid: 100, bundle: bundle),
      ItemFrame(x: -1600, y: 0, width: 24, height: 24), false)
    let selected = item(bundle, x: -1600, onscreen: false,
      window: scenario == "ambiguous" ? nil : (scenario == "unbound" ? 11 : 10))
    func peer(_ id: UInt32 = 11, pid: Int32 = 100, owner: String = bundle) -> Window {
      (.init(id: id, pid: pid, bundle: owner), ItemFrame(x: -1650, y: -900, width: 24, height: 24), false)
    }
    var before = [source, peer()]
    var live = [peer(), source]
    switch scenario {
    case "single": before = [source]; live = [source]
    case "unrelated": live.append(peer(12, pid: 200, owner: "example.other"))
    case "new": before = [source]
    case "removed": live = [source]
    case "shift": live[0].frame = ItemFrame(x: -1620, y: -900, width: 24, height: 24)
    case "resize": live[0].frame = ItemFrame(x: -1650, y: -900, width: 34, height: 24)
    case "visible": live[0].isOnscreen = true
    case "reused": live[0] = peer(pid: 200, owner: "example.other")
    case "replacement": live[0] = peer(12)
    case "rival": live.append(peer(12, pid: 200))
    case "previousRival": before.append(peer(12, pid: 200))
    case "missing": before = [peer()]; live = before
    default: break
    }
    let allowed = NativeMenuBarController.promotionSourceStillMatches(source.binding, item: selected,
      before: before, live: live)
    #expect(allowed == ["single", "stable", "unrelated"].contains(scenario))
  }

  @Test("A promotion rebinds the selected AX frame and checks the row again before lifting",
    arguments: ["stable", "otherWindow", "otherRow", "missing", "resized", "unbound", "ambiguous",
      "replaced", "visible", "anchor", "cancelled"], [false, true])
  func recheckPromotion(_ event: String, second: Bool) async throws {
    typealias Window = NativeMenuBarController.StatusWindow
    let bundle = "example.source"
    let y: Double = second ? -1117 : 0
    let source = item(bundle, x: -900, y: y + 6.5, onscreen: false, window: event == "unbound" ? nil : 10)
    let original = try #require(source.observation.frame)
    let selected: Window = (.init(id: 10, pid: 100, bundle: bundle),
      ItemFrame(x: -900, y: y, width: 24, height: 37), false)
    let peer: Window = (.init(id: 11, pid: 100, bundle: bundle),
      ItemFrame(x: event == "ambiguous" ? -900 : -830, y: y, width: 24, height: 37), false)
    let anchor: Window = (.init(id: 12, pid: 200, bundle: "example.peer"),
      ItemFrame(x: 1200, y: y, width: 24, height: 37), true)
    var live = [anchor, peer, selected]
    var reads = [String]()
    do {
      let windows = try await NativeMenuBarController.recheckPromotion(source.observation, row: [selected, peer, anchor],
        safeFrame: ItemFrame(x: 956, y: y, width: 772, height: 37),
        readFrame: {
          reads.append("AX")
          await Task.yield()
          switch event {
          case "otherWindow": return ItemFrame(x: -830, y: original.y, width: 24, height: 24)
          case "otherRow": return ItemFrame(x: -900, y: second ? 6.5 : -1110.5, width: 24, height: 24)
          case "resized": return ItemFrame(x: -900, y: original.y, width: 26, height: 24)
          case "missing": throw NativeMenuActionError.inventoryUnavailable
          case "cancelled": throw CancellationError()
          case "replaced": live[2].binding = .init(id: 10, pid: 201, bundle: bundle)
          case "visible": live[2].isOnscreen = true
          case "anchor": live[0].frame = ItemFrame(x: 1176, y: y, width: 24, height: 37)
          default: break
          }
          return original
        }, readWindows: { reads.append("row"); return live })
      #expect(windows.map(\.binding) == live.map(\.binding))
      #expect(event == "stable")
    } catch is CancellationError {
      #expect(event == "cancelled")
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(event != "stable" && event != "cancelled")
    }
    let checksRow = ["stable", "replaced", "visible", "anchor"].contains(event)
    #expect(reads == (checksRow ? ["AX", "row"] : ["AX"]))
  }

  @Test("Hiding rechecks the verified visible source before taking a new drag origin",
    arguments: [false, true])
  func recheckHideSource(compact: Bool) {
    typealias Window = NativeMenuBarController.StatusWindow
    func window(_ id: UInt32, x: Double, visible: Bool = true, pid: Int32 = 100) -> Window {
      (.init(id: id, pid: pid, bundle: "example.\(pid)"),
        ItemFrame(x: x, y: 0, width: 24, height: 24), visible)
    }
    let source = window(10, x: 1180)
    let peer = window(20, x: 1230, pid: 200)
    let landed = window(10, x: compact ? 960 : -1700, visible: compact)
    func matches(_ live: [Window]) -> Bool {
      NativeMenuBarController.hideSourceStillMatches(source.binding, verifiedRow: [source, peer],
        live: live, row: safe)
    }
    #expect(matches([peer, source]))
    #expect(!matches([landed, peer]))
    #expect(!matches([window(10, x: 1180, visible: false), peer]))
    #expect(!matches([window(10, x: 1180, pid: 400), peer]))
    #expect(!matches([source, peer, window(30, x: 1180, pid: 300)]))
    #expect(!NativeMenuBarController.hideSourceStillMatches(source.binding, verifiedRow: [peer],
      live: [peer], row: safe))
  }

  @Test("A return waits if the destination crosses the launcher or a neighbour enters the gap")
  func recheckReturnDestination() {
    typealias Window = NativeMenuBarController.StatusWindow
    func window(_ id: UInt32, x: Double, y: Double = 0, visible: Bool = true, pid: Int32 = 200) -> Window {
      (.init(id: id, pid: pid, bundle: "example.peer"),
        ItemFrame(x: x, y: y, width: 24, height: 24), visible)
    }
    let anchor = window(20, x: 1180)
    let launcher = window(30, x: 1250, pid: 300)
    let previous = [window(10, x: -1600, visible: false), anchor, launcher]
    func matches(_ live: [Window]) -> Bool {
      NativeMenuBarController.returnDestinationStillMatches(previous, live: live, row: safe)
    }
    #expect(matches([launcher, anchor, window(40, x: 1140, y: -900), window(50, x: -1500, visible: false)]))
    #expect(!matches([window(20, x: 1330), launcher]))
    #expect(!matches([window(20, x: 1180, visible: false), launcher]))
    #expect(!matches([window(20, x: 1180, pid: 400), launcher]))
    #expect(!matches([anchor, window(30, x: 1140, pid: 300)]))
    #expect(!matches([anchor, launcher, window(40, x: 1140)]))
    #expect(!matches([anchor]))
  }

  @Test("Clipped, hidden, unrelated-row, and source windows cannot become the visible anchor")
  func rejectsUnsafeAnchors() {
    let source = item("example.source", x: 1040)
    let visible = item("example.visible", x: 1100)
    let candidates = [source, item("example.hidden", x: -1600),
      item("example.clipped", x: 1020, onscreen: false),
      item("example.other-row", x: 1020, y: -1440),
      item("example.cutoff", x: 895), visible]
    #expect(anchor(candidates, excluding: source)?.observation.runtimeID == visible.observation.runtimeID)
    #expect(anchor([source], excluding: source) == nil)
  }

  @Test("A late clipped return follows landed peers but stops at a protected neighbour or the launcher")
  func lateClippedAnchor() throws {
    let source = item("example.middle", x: -1600, onscreen: false, window: 10)
    let left = item("example.left", x: 1040, window: 20)
    let right = item("example.right", x: 1180, window: 30)
    let system = item("com.apple.controlcenter", x: 1110, window: 40)
    let beyond = item("example.beyond", x: 1330, window: 50)
    let placement = NativeMenuBarController.VisiblePlacement.afterClippedPeers(["example.left"])
    let candidates = [right, source, left]
    #expect(try explicitAnchor(placement, items: candidates, source: source) == right)
    #expect(try explicitAnchor(placement, items: candidates + [system], source: source) == system)
    #expect(try explicitAnchor(placement, items: [source, left, beyond], source: source) == nil)
    #expect(try explicitAnchor(placement, items: [source, right], source: source) == right)
    #expect(try explicitAnchor(.leftmost, items: candidates, source: source) == left)
  }

  @Test("Explicit preview destinations preserve the requested system or app anchor and terminal slot")
  func preservesExplicitAnchors() throws {
    let source = item("example.source", x: -1600, window: 10)
    let system = item("com.apple.controlcenter", x: 1050, window: 20)
    let app = item("example.visible", x: 1150, window: 30)
    let candidates = [source, system, app]
    for target in [system, app] {
      #expect(try explicitAnchor(.before(target), items: candidates, source: source) == target)
    }
    #expect(try explicitAnchor(.beforeLauncher, items: candidates, source: source) == nil)
    #expect(try explicitAnchor(.leftmost, items: candidates, source: source) == system)

    let replacement = item("example.visible", x: 1150, window: 31)
    for current in [[source, system], [source, system, replacement], [source, system, app, app]] {
      #expect(throws: (any Error).self) {
        try explicitAnchor(.before(app), items: current, source: source)
      }
    }
    #expect(throws: (any Error).self) {
      try explicitAnchor(.before(source), items: candidates, source: source)
    }
  }

  @Test("A landing needs stationary frames and rejects a row change or resize even during a slide")
  func landingFrames() throws {
    let settled = NativeMenuBarController.landingFramesSettled
    let start = ItemFrame(x: 1010, y: 0, width: 24, height: 24)
    let end = ItemFrame(x: 1020, y: 0, width: 24, height: 24)
    #expect(try !settled((start, end), (boundary, boundary)))
    #expect(try !settled((end, end), (end, start)))
    #expect(try settled((end, end), (boundary, boundary)))
    for changed in [ItemFrame(x: 1020, y: 24, width: 24, height: 24),
      ItemFrame(x: 1020, y: 0, width: 25, height: 24), ItemFrame(x: 1020, y: 0, width: 24, height: 23)] {
      #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        try settled((start, end), (end, changed))
      }
    }
  }

  @Test("A promoted icon and both controls must settle across consecutive polls",
    arguments: ["icon", "window", "boundary", "launcher"])
  func promotionConfirmation(_ changed: String) {
    func landing(_ offset: Double, y: Double = 0, width: Double = 24) -> NativeMenuBarController.PromotionLanding {
      func frame(_ part: String, _ x: Double) -> ItemFrame {
        ItemFrame(x: part == changed ? x + offset : x, y: part == changed ? y : 0,
          width: part == changed ? width : 24, height: 24)
      }
      return .init(icon: frame("icon", 1030), window: frame("window", 1030),
        boundary: frame("boundary", 910), launcher: frame("launcher", 1054))
    }
    let original = landing(-1900), sliding = landing(-5), final = landing(0)
    #expect(!sliding.confirms(nil, from: original))
    #expect(!final.confirms(sliding, from: original))
    for transient in [landing(0, y: 30), landing(0, width: 26)] {
      #expect(!transient.confirms(final, from: original))
      #expect(!transient.confirms(transient, from: original))
      #expect(!final.confirms(transient, from: original))
    }
    #expect(final.confirms(final, from: original))
  }

  @Test("Showing one source reserves room without pushing the boundary behind the safe edge")
  func checksCapacity() {
    let anchor = ItemFrame(x: 1050, y: 0, width: 24, height: 24)
    #expect(NativeMenuBarController.canShowWhileConcealed(sourceWidth: 24,
      anchor: anchor, boundary: boundary, safeFrame: safe))
    for width in [Double.nan, .infinity, 0, -1, 101] {
      #expect(!NativeMenuBarController.canShowWhileConcealed(sourceWidth: width,
        anchor: anchor, boundary: boundary, safeFrame: safe))
    }
    #expect(!NativeMenuBarController.canShowWhileConcealed(sourceWidth: 24,
      anchor: ItemFrame(x: 910, y: 0, width: 24, height: 24), boundary: boundary, safeFrame: safe))
  }

  private func anchor(_ items: [ClassifiedSourceItem], excluding source: ClassifiedSourceItem) -> ClassifiedSourceItem? {
    NativeMenuBarController.leftmostVisibleSource(in: items, excluding: source.observation.runtimeID,
      boundary: boundary, safeFrame: safe, displayFrame: display)
  }

  private func explicitAnchor(_ placement: NativeMenuBarController.VisiblePlacement,
    items: [ClassifiedSourceItem], source: ClassifiedSourceItem) throws -> ClassifiedSourceItem? {
    try NativeMenuBarController.visiblePlacementAnchor(for: placement, in: items,
      excluding: source.observation.runtimeID, boundary: boundary,
      launcher: ItemFrame(x: 1250, y: 0, width: 24, height: 24), safeFrame: safe, displayFrame: display)
  }

  private func item(_ bundle: String, x: Double, y: Double = 0, onscreen: Bool = true,
    window: UInt32? = nil) -> ClassifiedSourceItem {
    IdentityAssessor().classify([RawSourceItemObservation(runtimeID: bundle, processIdentifier: 100,
      bundleIdentifier: bundle, applicationName: bundle, role: "AXMenuBarItem",
      frame: ItemFrame(x: x, y: y, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: onscreen,
      statusWindowIdentifier: window)])[0]
  }
}
