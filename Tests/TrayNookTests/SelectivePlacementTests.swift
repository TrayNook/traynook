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
    #expect(NativeMenuBarController.isOffscreenReturn(source, boundary: boundary, windows: [bound]))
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
    #expect(system.manageability.status == .protected)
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
      excluding: source.observation.runtimeID, boundary: boundary, safeFrame: safe, displayFrame: display)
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
