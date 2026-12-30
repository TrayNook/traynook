import AppKit
import Testing

@testable import TrayNook

@Suite("Native interaction lifetime")
@MainActor
struct NativeMenuInteractionTests {
  @Test("A production handoff releases the foreground wait without inferring dismissal")
  func foregroundBudget() {
    for observed in [false, true] {
      #expect(NativeMenuInteraction.observationLimit(observed: observed, retaining: true) == .milliseconds(1500))
    }
    #expect(NativeMenuInteraction.observationLimit(observed: false, retaining: false) == .milliseconds(1500))
    #expect(NativeMenuInteraction.observationLimit(observed: true, retaining: false) == .seconds(60))
  }

  @Test("An unresponsive WindowServer cannot hold a handoff or prove menu dismissal",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func stalledWindowRead() async throws {
    let gate = DispatchSemaphore(value: 0)
    let reader = NativeMenuInteraction.WindowReader(label: "test.menuWindows", timeout: .milliseconds(220)) { _ in
      _ = gate.wait(timeout: .now() + 5)
      return .init(visibleIDs: [], panelIDs: [], normalWindowIDs: [])
    }
    defer { reader.shutdown(); gate.signal() }
    let start = ContinuousClock.now
    let created = await NativeMenuInteraction(processIdentifier: ProcessInfo.processInfo.processIdentifier,
      observeMenuNotifications: false, windows: reader)
    let interaction = try #require(created)
    defer { interaction.cancel() }
    #expect(start.duration(to: .now) < .seconds(1))
    let waiting = ContinuousClock.now
    #expect(await !interaction.waitForDismissal(retainingObservationOnTimeout: true))
    let elapsed = waiting.duration(to: .now)
    #expect(elapsed >= .milliseconds(1500) && elapsed < .seconds(2))
    #expect(!interaction.observedInterface)
  }

  @Test("An unknown interface times out without returning the item")
  func unobservedAction() async {
    var now = ContinuousClock.now
    let result = await MenuHandoff.waitForReturn(dismissed: false, isPending: { true },
      sample: { .unknown }, observing: { _ in Issue.record("No interface was observed") },
      ready: { true }, now: { now }, pause: { now = now.advanced(by: .seconds(60)) })
    #expect(!result)
  }

  @Test("A long menu must close and the pointer must settle before automatic return")
  func backgroundReturn() async {
    var now = ContinuousClock.now
    var tick = 0
    var transitions: [Bool] = []
    let result = await MenuHandoff.waitForReturn(dismissed: false, isPending: { tick < 6 },
      sample: { tick < 3 ? .open : .dismissed }, observing: { transitions.append($0) },
      ready: { tick >= 4 }, now: { now }, pause: {
        tick += 1
        now = now.advanced(by: .seconds(45))
      })
    #expect(result && tick == 4)
    #expect(transitions == [true, false])
  }

  @Test("A watcher superseded during a window read never restores the next interaction")
  func replacedWhileReading() async {
    var pending = true
    let ready = await MenuHandoff.waitForReturn(dismissed: false, isPending: { pending },
      sample: { pending = false; return .dismissed },
      observing: { _ in Issue.record("Retired watcher published stale state") },
      ready: { true }, pause: {})
    #expect(!ready)
  }

  @Test("A focus check cannot return a superseded icon")
  func replacedWhileCheckingFocus() async {
    var pending = true
    let ready = await MenuHandoff.waitForReturn(dismissed: true, isPending: { pending },
      sample: { Issue.record("The menu already closed"); return .dismissed },
      observing: { _ in }, ready: { pending = false; return true }, pause: {})
    #expect(!ready)
  }

  @Test("Closing a popup over a foreground editor does not authorize an automatic drag",
    arguments: [false, true])
  func editorKeepsFocus(existing: Bool) async throws {
    let editor = window(1, layer: .normalWindow)
    let popup = window(2, layer: .popUpMenuWindow)
    let start = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: existing ? [1] : [])
    #expect(try !dismissed(&state, windows: [editor, popup], at: start))
    #expect(try !dismissed(&state, windows: [editor], at: start.advanced(by: .seconds(1))))
    #expect(try dismissed(&state, windows: [editor], at: start.advanced(by: .seconds(2))))

    let visible = try #require(NativeMenuInteraction.windowSnapshot(in: [editor as NSDictionary],
      owner: 100, menuBarRows: []))
    var tick = 0
    let ready = await MenuHandoff.waitForReturn(dismissed: true, isPending: { tick < 5 },
      sample: { Issue.record("The menu already closed"); return .unknown }, observing: { _ in },
      ready: {
        await NativeMenuInteraction.allowsAutomaticReturn(of: 100, foreground: tick < 4 ? 100 : 200,
          read: { _ in visible })
      }, now: { start.advanced(by: .seconds(tick * 30)) }, pause: { tick += 1 })
    #expect(ready && tick == 4)
    // The app regained focus while the selected icon was being rebound.
    let pressAllowed = NativeMenuInteraction.allowsReturnPress(of: 100, foreground: 100, read: { _ in visible })
    #expect(!pressAllowed)
  }

  @Test("An empty foreground app can return, while a panel or an uncertain read blocks the drag",
    arguments: ["onlyIcon", "panel", "unknown", "noForeground", "background"])
  func returnFocus(_ change: String) async {
    let snapshot: NativeMenuInteraction.WindowSnapshot? = change == "unknown" ? nil :
      .init(visibleIDs: [1], panelIDs: change == "onlyIcon" ? [] : [1], normalWindowIDs: [])
    let foreground: Int32? = change == "noForeground" ? nil : (change == "background" ? 101 : 100)
    let allowed = change == "onlyIcon" || change == "background"
    #expect(await NativeMenuInteraction.allowsAutomaticReturn(of: 100, foreground: foreground,
      read: { _ in snapshot }) == allowed)
    #expect(NativeMenuInteraction.allowsReturnPress(of: 100, foreground: foreground,
      read: { _ in snapshot }) == allowed)
  }

  @Test("Custom status-level panels are observed without treating source icons as panels")
  func statusLevelPanels() {
    let layer = Int(CGWindowLevelForKey(.statusWindow))
    let rows = [CGRect(x: 0, y: 0, width: 1728, height: 37)]
    #expect(NativeMenuInteraction.isPanelWindow(
      frame: CGRect(x: 900, y: 30, width: 420, height: 300), layer: layer, menuBarRows: rows))
    #expect(NativeMenuInteraction.isPanelWindow(
      frame: CGRect(x: 900, y: 80, width: 300, height: 50), layer: layer, menuBarRows: rows))
    #expect(!NativeMenuInteraction.isPanelWindow(
      frame: CGRect(x: 1100, y: 0, width: 38, height: 37), layer: layer, menuBarRows: rows))
    #expect(!NativeMenuInteraction.isPanelWindow(
      frame: CGRect(x: 1100, y: 0, width: 38, height: 37), layer: layer, menuBarRows: []))
  }

  @Test("A short status-level panel blocks return even when it overlaps a menu bar on either display",
    arguments: [CGRect(x: 900, y: 35, width: 280, height: 48),
      CGRect(x: 2350, y: -334, width: 220, height: 34),
      CGRect(x: 2350, y: 0, width: 220, height: 37)])
  func shortPanelKeepsFocus(_ frame: CGRect) async throws {
    let rows = [CGRect(x: 0, y: 0, width: 1728, height: 37),
      CGRect(x: 1728, y: -356, width: 1920, height: 24)]
    func snapshot(_ frames: [CGRect]) throws -> NativeMenuInteraction.WindowSnapshot {
      let windows: [NSDictionary] = frames.enumerated().map { index, rect in
        [kCGWindowOwnerPID as String: 100, kCGWindowNumber as String: index + 1,
          kCGWindowLayer as String: CGWindowLevelForKey(.statusWindow),
          kCGWindowBounds as String: rect.dictionaryRepresentation] as NSDictionary
      }
      return try #require(NativeMenuInteraction.windowSnapshot(in: windows, owner: 100, menuBarRows: rows))
    }
    let icons = [CGRect(x: 1100, y: 0, width: 38, height: 37),
      CGRect(x: 2300, y: -356, width: 38, height: 24),
      CGRect(x: -1000, y: 0, width: 38, height: 37)]
    let before = try snapshot(icons)
    #expect(before.hasOnlyStatusItems)
    let open = try snapshot(icons + [frame])
    #expect(open.panelIDs == [4])
    let ready = await NativeMenuInteraction.allowsAutomaticReturn(of: 100, foreground: 100, read: { _ in open })
    let press = NativeMenuInteraction.allowsReturnPress(of: 100, foreground: 100, read: { _ in open })
    #expect(!ready && !press)
    var state = NativeMenuInteraction.DismissalState(windowsBefore: before.visibleIDs)
    let start = ContinuousClock.now
    let initial = state.dismissed(currentWindows: open.visibleIDs, candidatePanels: open.panelIDs, at: start)
    #expect(!initial && state.observedInterface)
    let closing = state.dismissed(currentWindows: before.visibleIDs, at: start.advanced(by: .seconds(1)))
    let closed = state.dismissed(currentWindows: before.visibleIDs, at: start.advanced(by: .seconds(2)))
    #expect(!closing && closed)
  }

  @Test("A long-lived menu retains its dismissal state after the foreground timeout")
  func longMenuStillCloses() {
    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [1])
    state.menuOpened()
    let stillOpen = state.dismissed(currentWindows: [1], at: started.advanced(by: .seconds(61)))
    #expect(!stillOpen)
    #expect(state.observedInterface)
    state.menusClosed(at: started.advanced(by: .seconds(62)))
    let justClosed = state.dismissed(currentWindows: [1], at: started.advanced(by: .seconds(62)))
    #expect(!justClosed)
    let dismissed = state.dismissed(currentWindows: [1], at: started.advanced(by: .milliseconds(62_200)))
    #expect(dismissed)
  }

  @Test("Menu dismissal waits for its observed panel, while existing windows remain irrelevant")
  func menuAndPanelDismissTogether() {
    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [1])
    state.menuOpened()
    let menuAndPanel = state.dismissed(currentWindows: [1, 2], at: started)
    #expect(!menuAndPanel)
    state.menusClosed(at: started)
    let panelRemains = state.dismissed(currentWindows: [1, 2], at: started.advanced(by: .seconds(1)))
    #expect(!panelRemains)
    let panelJustClosed = state.dismissed(currentWindows: [1], at: started.advanced(by: .seconds(2)))
    #expect(!panelJustClosed)
    let dismissed = state.dismissed(currentWindows: [1], at: started.advanced(by: .milliseconds(2_200)))
    #expect(dismissed)
  }

  @Test("An ordinary window never keeps an observed menu handoff open",
    arguments: [-1, 0, 1])
  func ordinaryWindowDoesNotHoldMenu(opensRelativeToMenu: Int) throws {
    let ordinary = window(2, layer: .normalWindow)
    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [])
    if opensRelativeToMenu < 0 {
      #expect(try !dismissed(&state, windows: [ordinary], at: started))
    }
    state.menuOpened()
    let whileOpen = opensRelativeToMenu <= 0 ? [ordinary] : []
    #expect(try !dismissed(&state, windows: whileOpen, at: started))
    state.menusClosed(at: started)
    #expect(try !dismissed(&state, windows: [ordinary], at: started))
    #expect(try dismissed(&state, windows: [ordinary], at: started.advanced(by: .milliseconds(200))))
  }

  @Test("A replacement popup extends handoff without tracking an ordinary window")
  func popupReplacementDoesNotTrackOrdinaryWindow() throws {
    let ordinary = window(1, layer: .normalWindow)
    let firstMenu = window(2, layer: .popUpMenuWindow)
    let secondMenu = window(3, layer: .popUpMenuWindow, layerOffset: -1)
    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [])
    #expect(try !dismissed(&state, windows: [ordinary, firstMenu], at: started))
    #expect(try !dismissed(&state, windows: [ordinary], at: started.advanced(by: .milliseconds(100))))
    #expect(try !dismissed(&state, windows: [ordinary, secondMenu], at: started.advanced(by: .milliseconds(200))))
    #expect(try !dismissed(&state, windows: [ordinary], at: started.advanced(by: .milliseconds(300))))
    #expect(try dismissed(&state, windows: [ordinary], at: started.advanced(by: .milliseconds(500))))
  }

  @Test("A custom panel at normal window level still holds a panel-only handoff")
  func customPanelWithoutMenuRemainsTracked() throws {
    let panel = window(2, layer: .normalWindow)
    let unrelatedMenu = window(3, layer: .popUpMenuWindow, owner: 101)
    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [1])
    let existing = window(1, layer: .normalWindow)
    #expect(try !dismissed(&state, windows: [existing, panel, unrelatedMenu], at: started))
    #expect(state.observedWindowIDs == [2])
    #expect(try !dismissed(&state, windows: [existing, panel, unrelatedMenu], at: started.advanced(by: .seconds(1))))
    #expect(try !dismissed(&state, windows: [existing, unrelatedMenu], at: started.advanced(by: .seconds(2))))
    #expect(try dismissed(&state, windows: [existing, unrelatedMenu], at: started.advanced(by: .milliseconds(2_200))))
  }

  @Test("Unavailable window metadata and unobserved UI cannot prove dismissal")
  func missingMetadataDoesNotDismiss() {
    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [])
    let unobserved = state.dismissed(currentWindows: [], at: started.advanced(by: .seconds(90)))
    #expect(!unobserved)
    let appeared = state.dismissed(currentWindows: [2], at: started)
    #expect(!appeared)
    let unavailable = state.dismissed(currentWindows: nil, at: started.advanced(by: .seconds(90)))
    #expect(!unavailable)
  }

  @Test("An observed panel remains open when the same window moves into source-row geometry")
  func panelShapeChangeIsNotClosure() throws {
    let row = CGRect(x: 0, y: 0, width: 1728, height: 37)
    func metadata(_ bounds: NSDictionary) -> [NSDictionary] {
      [[kCGWindowOwnerPID as String: NSNumber(value: 100),
        kCGWindowNumber as String: NSNumber(value: 2),
        kCGWindowLayer as String: NSNumber(value: CGWindowLevelForKey(.statusWindow)),
        kCGWindowBounds as String: bounds]]
    }
    let panel = try #require(NativeMenuInteraction.windowSnapshot(in: metadata(
      CGRect(x: 900, y: 30, width: 420, height: 300).dictionaryRepresentation as NSDictionary),
      owner: 100, menuBarRows: [row]))
    let moved = try #require(NativeMenuInteraction.windowSnapshot(in: metadata(
      CGRect(x: 1100, y: 0, width: 38, height: 37).dictionaryRepresentation as NSDictionary),
      owner: 100, menuBarRows: [row]))
    let malformed = try #require(NativeMenuInteraction.windowSnapshot(in: metadata([:]),
      owner: 100, menuBarRows: [row]))
    #expect(moved.panelIDs.isEmpty)
    #expect(moved.hasOnlyStatusItems)
    #expect(!malformed.hasOnlyStatusItems)
    #expect(moved.visibleIDs == [2])
    #expect(malformed.visibleIDs == [2])

    let started = ContinuousClock.now
    var state = NativeMenuInteraction.DismissalState(windowsBefore: [])
    let appeared = state.dismissed(currentWindows: panel.visibleIDs,
      candidatePanels: panel.panelIDs, at: started)
    #expect(!appeared)
    let resized = state.dismissed(currentWindows: moved.visibleIDs,
      candidatePanels: moved.panelIDs, at: started.advanced(by: .seconds(1)))
    #expect(!resized)
    let stillOpen = state.dismissed(currentWindows: malformed.visibleIDs,
      candidatePanels: malformed.panelIDs, at: started.advanced(by: .seconds(2)))
    #expect(!stillOpen)
  }

  @Test("Incomplete owner and ID enumeration cannot prove an observed panel closed")
  func incompleteWindowEnumerationIsUnknown() {
    #expect(NativeMenuInteraction.windowSnapshot(in: nil, owner: 100, menuBarRows: []) == nil)
    #expect(NativeMenuInteraction.windowSnapshot(in: [[kCGWindowOwnerPID as String: NSNumber(value: 100)]],
      owner: 100, menuBarRows: []) == nil)
    #expect(NativeMenuInteraction.windowSnapshot(in: [[kCGWindowNumber as String: NSNumber(value: 2)]],
      owner: 100, menuBarRows: []) == nil)
  }

  private func window(_ id: UInt32, layer: CGWindowLevelKey, layerOffset: Int32 = 0,
    owner: Int32 = 100) -> [String: Any] {
    [kCGWindowOwnerPID as String: NSNumber(value: owner),
      kCGWindowNumber as String: NSNumber(value: id),
      kCGWindowLayer as String: NSNumber(value: CGWindowLevelForKey(layer) + layerOffset),
      kCGWindowBounds as String: CGRect(x: 800, y: 50, width: 450, height: 350).dictionaryRepresentation]
  }

  private func dismissed(_ state: inout NativeMenuInteraction.DismissalState,
    windows: [[String: Any]], at now: ContinuousClock.Instant) throws -> Bool {
    let snapshot = try #require(NativeMenuInteraction.windowSnapshot(in: windows as [NSDictionary], owner: 100,
      menuBarRows: [CGRect(x: 0, y: 0, width: 1728, height: 37)]))
    return state.dismissed(currentWindows: snapshot.visibleIDs, candidatePanels: snapshot.panelIDs,
      candidateNormalWindows: snapshot.normalWindowIDs, at: now)
  }
}
