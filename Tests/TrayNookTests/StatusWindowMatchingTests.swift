import ApplicationServices
import CoreGraphics
import Foundation
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Optional native status-window readback")
@MainActor
struct StatusWindowMatchingTests {
  private let frame = ItemFrame(x: 1200, y: 6, width: 24, height: 24)

  @Test("Only a complete Show or Open command for this app can replace a hidden menu press")
  func openOwnerCommand() {
    for name in ["Source", "Sample App", "Sample + Tools", "Погода", "時計"] {
      #expect(NativeMenuBarController.opensOwner("Show " + name, named: name))
      #expect(NativeMenuBarController.opensOwner("Open " + name, named: name))
      for title in ["", name, "Show", "Open…", "Show Another App", "Show " + name + " Settings",
        "Open " + name + "…", "Hide " + name, "Quit " + name, "Open " + name + " at Login"] {
        #expect(!NativeMenuBarController.opensOwner(title, named: name))
      }
    }
    #expect(!NativeMenuBarController.opensOwner("Open ", named: ""))
  }

  @Test("Dropdown actions use only an advertised native action and never silently switch to mouse input")
  func directActionSelection() {
    typealias Activation = NativeMenuBarController.Activation
    let both = ["AXShowMenu", "AXPress"]
    #expect(Activation.primary.action(in: both) == "AXPress")
    #expect(Activation.primary.action(in: ["AXShowMenu"]) == "AXShowMenu")
    #expect(Activation.secondary.action(in: both) == "AXShowMenu")
    #expect(Activation.secondary.action(in: ["AXPress"]) == nil)
    for mode in [Activation.primary, .secondary, .inPlace] {
      #expect(!mode.usesMouse)
      #expect(mode.action(in: ["AXRaise"]) == nil)
    }
    for mode in [Activation.mouse, .secondaryMouse] {
      #expect(mode.usesMouse && mode.action(in: both) == nil)
    }
  }

  @Test("Normal clicks show the real icon and never choose a command from its menu")
  func nativeMenuHandoff() {
    typealias Controller = NativeMenuBarController
    let row = ItemFrame(x: 900, y: 0, width: 772, height: 37)
    let offscreen = ItemFrame(x: -1856, y: 6.5, width: 24, height: 24)
    let clipped = ItemFrame(x: 890, y: 6.5, width: 24, height: 24)
    for mode in [Controller.Activation.primary, .secondary, .mouse, .secondaryMouse, .inPlace] {
      let shows = mode != .inPlace
      #expect(mode.showsIcon == shows)
      #expect(!mode.needsPromotion(item(), safeFrame: row))
      for source in [item(frame: offscreen, visible: false), item(frame: offscreen),
        item(frame: clipped), item(visible: false)] {
        #expect(mode.needsPromotion(source, safeFrame: row) == shows)
      }
      for placement in [Controller.InPlaceActivation.hidden, .visible] {
        #expect(placement.canUseOpenCommand(for: "AXPress", activation: mode)
          == (mode == .inPlace && placement == .hidden))
        #expect(!placement.canUseOpenCommand(for: "AXShowMenu", activation: mode))
      }
    }
  }

  @Test("Only the selected hidden item behind our divider can use its in-place binding",
    arguments: ["single", "siblings", "wrongSibling", "notConcealed", "newProcess", "newWindow",
      "visible", "wrongSide", "anotherRow", "unbound"])
  func hiddenActionBinding(_ change: String) throws {
    let hidden = ItemFrame(x: -1050, y: 6, width: 24, height: 24)
    let source = item(frame: hidden, identifier: "main", visible: false)
    let sibling = RawSourceItemObservation(runtimeID: "100:1", processIdentifier: 100,
      bundleIdentifier: "example.source", applicationName: nil, role: "AXMenuBarItem",
      frame: ItemFrame(x: -1080, y: 6, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(identifierCandidate: "other"),
      observedOrder: 1, isOnscreen: false, statusWindowIdentifier: 12)
    let group = change == "siblings" || change == "wrongSibling"
    let items = IdentityAssessor().classify(group ? [source, sibling] : [source])
    let key = try #require(items[change == "wrongSibling" ? 1 : 0].identity.persistentKey)
    let owners: [String: Int32] = change == "notConcealed" ? [:] : [key: change == "newProcess" ? 200 : 100]
    let target = window(id: change == "newWindow" ? 11 : (change == "unbound" ? 0 : 10),
      frame: hidden, isOnscreen: change == "visible")
    let route = NativeMenuBarController.inPlaceActivation(items[0], window: target, concealedSources: owners,
      boundary: ItemFrame(x: change == "wrongSide" ? -1200 : -1010, y: 6, width: 2050, height: 24),
      safeFrame: ItemFrame(x: 0, y: change == "anotherRow" ? -900 : 0, width: 1728, height: 37),
      display: ItemFrame(x: 0, y: 0, width: 1728, height: 1117), inventory: nil, live: [target], displays: [])
    let expected: NativeMenuBarController.InPlaceActivation? = change == "single" || change == "siblings" ? .hidden : nil
    #expect(route == expected)
  }

  @Test("An ordinary visible or clipped item keeps its native command routing")
  func visibleAndClippedActions() {
    func route(x: Double, onscreen: Bool) -> NativeMenuBarController.InPlaceActivation? {
      let frame = ItemFrame(x: x, y: 6.5, width: 24, height: 24)
      let source = IdentityAssessor().classify([item(frame: frame, visible: onscreen)])[0]
      let target = window(frame: frame, isOnscreen: onscreen)
      return NativeMenuBarController.inPlaceActivation(source, window: target, concealedSources: [:],
        boundary: ItemFrame(x: 1170, y: 6.5, width: 2, height: 24),
        safeFrame: ItemFrame(x: 940, y: 0, width: 788, height: 37),
        display: ItemFrame(x: 0, y: 0, width: 1728, height: 1117),
        occlusion: ItemFrame(x: 788, y: 0, width: 152, height: 37),
        inventory: nil, live: [target], displays: [])
    }
    for x in [1200.0, 850.0] {
      let placement = route(x: x, onscreen: true)
      #expect(placement == .visible)
      #expect(placement?.canUseOpenCommand(for: "AXPress", activation: .inPlace) == false)
      #expect(placement?.canUseOpenCommand(for: "AXShowMenu", activation: .inPlace) == false)
    }
    let clipped = route(x: 850, onscreen: false)
    #expect(clipped == .hidden)
    #expect(clipped?.canUseOpenCommand(for: "AXPress", activation: .inPlace) == true)
    #expect(clipped?.canUseOpenCommand(for: "AXShowMenu", activation: .inPlace) == false)
    #expect(route(x: 700, onscreen: true) == nil)
  }

  @Test("A stale onscreen flag requires the same concealed window clear of every display",
    arguments: ["stale", "aligned", "alignedStale", "sameRow", "visibleMirror", "newVisibleMirror", "missingProof", "noDisplays", "missingMain",
      "axIntersects", "windowIntersects", "replaced", "moved", "duplicate", "wrongOwner", "notConcealed", "wrongSide"])
  func staleOnscreenAction(_ change: String) {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let upper = CGRect(x: -700, y: -1692, width: 3008, height: 1692)
    var displays = [main, upper]
    let nativeFrame = ItemFrame(x: -1856, y: 0, width: 38, height: 37)
    let axFrame = ItemFrame(x: change == "axIntersects" ? -1858 : -1849, y: 6.5, width: 24, height: 24)
    let source = IdentityAssessor().classify([item(frame: axFrame)])[0]
    let target = window(frame: nativeFrame)
    let visibleCopy = change == "visibleMirror" || change == "newVisibleMirror"
    let copy = window(id: 11,
      frame: ItemFrame(x: visibleCopy ? 1800 : -1278, y: change.hasPrefix("aligned") || change == "sameRow" ? 0 : -1692,
        width: 38, height: 24), isOnscreen: visibleCopy || ["alignedStale", "sameRow"].contains(change))
    let live = [target, copy]
    var verified = live.map {
      StatusWindowState(processIdentifier: $0.binding.pid, windowIdentifier: $0.binding.id,
        frame: $0.frame, isOnscreen: $0.isOnscreen)
    }
    switch change {
    case "newVisibleMirror": verified.removeLast()
    case "duplicate": verified.append(verified[0])
    case "noDisplays": displays = []
    case "missingMain": displays = [upper]
    case "aligned", "alignedStale": displays = [main, CGRect(x: 1728, y: 0, width: 1920, height: 1080)]
    case "axIntersects", "windowIntersects":
      // The left display overlaps exactly one of the two frames by one point.
      let edge = change == "axIntersects" ? -1857.0 : -1855.0
      displays.append(CGRect(x: edge - 1440, y: 1, width: 1440, height: 900))
    case "replaced", "moved":
      verified[0] = StatusWindowState(processIdentifier: 100, windowIdentifier: change == "replaced" ? 12 : 10,
        frame: ItemFrame(x: change == "moved" ? -1857 : -1856, y: 0, width: 38, height: 37), isOnscreen: true)
    default: break
    }
    let owners: [String: Int32] = change == "notConcealed" ? [:] : ["example.source": change == "wrongOwner" ? 200 : 100]
    let snapshot = InventorySnapshot(capturedAt: Date(), permission: .granted, items: [source],
      statusWindows: verified, warnings: [], metrics: .init(durationMilliseconds: 1,
        inspectedApplicationCount: 1, sourceItemCount: 1))
    let route = NativeMenuBarController.inPlaceActivation(source, window: target, concealedSources: owners,
      boundary: ItemFrame(x: change == "wrongSide" ? -1900 : -1818, y: 6.5, width: 3010, height: 24),
      safeFrame: ItemFrame(x: 940, y: 0, width: 788, height: 37), display: ItemFrame(main),
      inventory: change == "missingProof" ? nil : .init(snapshot: snapshot, before: live), live: live, displays: displays)
    let expected: NativeMenuBarController.InPlaceActivation? = ["stale", "aligned", "alignedStale"].contains(change) ? .hidden : nil
    #expect(route == expected)
    if let route {
      #expect(route.canUseOpenCommand(for: "AXPress", activation: .inPlace))
      #expect(!route.canUseOpenCommand(for: "AXShowMenu", activation: .inPlace))
    }
  }

  @Test("A hidden action follows the selected icon across app names, AX identifiers, ranks and menu styles",
    arguments: ["named", "ranked", "duplicateName", "menuOnly", "otherHidden", "otherStale", "wide",
      "wrongKey", "missingSibling", "ambiguous", "duplicateID", "moved", "owner", "newWindow",
      "lostWindow", "visibleMirror", "hiddenMirror", "staleMirror", "noAction", "expired",
      "panel", "newPanel", "movingPanel", "unverifiedPanel", "denied", "helper", "helperMismatch", "settledMirror",
      "paired", "pairedVisibleTarget", "pairedOffset", "pairedMissing", "pairedUnmeasured"])
  func staleSiblingAction(_ change: String) throws {
    typealias Controller = NativeMenuBarController
    let bundle = change == "ranked" ? "org.example.audio" : "net.example.widgets"
    let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let external = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
    let boundary = ItemFrame(x: -660, y: 0, width: 1930, height: 32)
    let panel = change.lowercased().contains("panel")
    let helper = change.hasPrefix("helper")
    let first = ItemFrame(x: -850, y: 0, width: change == "wide" ? 100 : 32, height: 32)
    let other = ItemFrame(x: change == "ambiguous" ? -840 :
      (["otherHidden", "otherStale"].contains(change) ? -890 : 1300), y: 0, width: 32, height: 32)
    let actions = change == "noAction" ? [] : change == "menuOnly" ? ["AXShowMenu"] : ["AXPress", "AXShowMenu"]
    func observation(_ id: UInt32, _ frame: ItemFrame, _ name: String, visible: Bool) -> RawSourceItemObservation {
      .init(runtimeID: "item:\(id)", processIdentifier: helper && id == 11 ? 101 : 100, bundleIdentifier: bundle,
        applicationName: change == "ranked" ? nil : "Погода", role: "AXMenuBarItem", frame: frame,
        actions: actions, metadata: .init(identifierCandidate: change == "ranked" ? nil :
          change == "duplicateName" ? "widget" : name), observedOrder: Int(id),
        isOnscreen: visible, statusWindowIdentifier: id)
    }
    let selected = observation(10, first, "primary", visible: true)
    let sibling = observation(change == "duplicateID" ? 10 : 11, other, "second", visible: change != "otherHidden")
    var items = IdentityAssessor().classify(panel ? [selected] : [selected, sibling])
    let source = items[0]
    let key = try #require(source.identity.persistentKey)
    if !panel {
      #expect(key == bundle + (["ranked", "duplicateName"].contains(change) ? "#w0" : "#ax:primary"))
    }
    if change == "missingSibling" { items.removeLast() }
    let target = window(bundle: bundle, frame: first)
    var before = [target]
    if panel {
      before.append(window(id: 12, bundle: bundle, frame: ItemFrame(x: 260, y: 120, width: 400, height: 240)))
    } else {
      before.append(window(id: 11, pid: change == "helper" ? 101 : 100, bundle: bundle, frame: other,
        isOnscreen: change != "otherHidden"))
    }
    if change.hasSuffix("Mirror") {
      before.append(window(id: 13, bundle: bundle,
        frame: ItemFrame(x: change == "visibleMirror" ? 1350 : -440, y: -1080, width: 32, height: 24),
        isOnscreen: change != "hiddenMirror"))
    }
    if change.hasPrefix("paired") {
      if change != "pairedMissing" {
        before.append(window(id: 13, bundle: bundle,
          frame: ItemFrame(x: change == "pairedVisibleTarget" ? 1600 : -442, y: -1080, width: 32, height: 24),
          isOnscreen: change == "pairedVisibleTarget"))
      }
      before.append(window(id: 14, bundle: bundle,
        frame: ItemFrame(x: change == "pairedOffset" ? 1709 : 1708, y: -1080, width: 32, height: 24)))
    }
    let verified = before.filter { $0.binding.id != 12 }.map { icon in
      let row: ItemFrame?
      if change.hasPrefix("paired"), icon.binding.id == 11 {
        row = ItemFrame(x: 0, y: 0, width: 1512, height: 32)
      } else if icon.binding.id == 14 && change != "pairedUnmeasured" {
        row = ItemFrame(x: 0, y: -1080, width: 1920, height: 24)
      } else { row = nil }
      return StatusWindowState(processIdentifier: icon.binding.pid, windowIdentifier: icon.binding.id,
        frame: icon.frame, isOnscreen: icon.isOnscreen, menuBarRow: row)
    }
    let snapshot = InventorySnapshot(capturedAt: change == "expired" ? .distantPast : Date(),
      permission: change == "denied" ? .denied : .granted, items: items,
      statusWindowRuntimeIDs: change == "unverifiedPanel" ? [10] : Set(before.map { $0.binding.id }),
      statusWindows: verified, warnings: [],
      metrics: .init(durationMilliseconds: 1, inspectedApplicationCount: helper ? 2 : 1, sourceItemCount: items.count))
    var live = before
    switch change {
    case "moved", "movingPanel": live[1].frame = ItemFrame(x: 1301, y: 0, width: 32, height: 32)
    case "owner": live[1].binding = .init(id: 11, pid: 101, bundle: bundle)
    case "newWindow": live.append(window(id: 88, bundle: bundle, frame: other))
    case "lostWindow": live.removeLast()
    case "newPanel": before.removeLast()
    case "settledMirror": live[2].isOnscreen = false
    default: live.reverse()
    }
    let hiddenKey = change == "wrongKey" ? try #require(items[1].identity.persistentKey) : key
    let placement = Controller.inPlaceActivation(source, window: target, concealedSources: [hiddenKey: 100],
      boundary: boundary, safeFrame: ItemFrame(x: 0, y: 0, width: 1512, height: 32), display: ItemFrame(main),
      inventory: .init(snapshot: snapshot, before: before.filter { $0.binding.pid == 100 }),
      live: live, displays: [main, external])
    let allowed = ["named", "ranked", "duplicateName", "menuOnly", "otherHidden", "otherStale", "wide",
      "hiddenMirror", "staleMirror", "settledMirror", "noAction", "panel", "paired", "helper"].contains(change)
    #expect((placement == .hidden) == allowed)
    if !panel {
      #expect(!Controller.isOffscreenReturn(source, boundary: boundary, windows: verified, displays: [main, external]))
    }
    let action = Controller.Activation.primary.action(in: actions)
    if change == "noAction" { #expect(action == nil) }
    else if let placement {
      #expect(action == (change == "menuOnly" ? "AXShowMenu" : "AXPress"))
      #expect(placement.canUseOpenCommand(for: try #require(action), activation: .inPlace) == (change != "menuOnly"))
    }
  }

  @Test("After reconnecting a display only the centered, measured hidden copy can be activated",
    arguments: ["main", "external", "padded", "sameHeight", "shifted", "duplicate", "visible", "missingRow",
      "wrongRow", "missingCopy", "newCopy", "visibleLater", "replacement", "unowned", "onDisplay", "third"])
  func reconnectedHiddenIcon(_ change: String) async throws {
    typealias Controller = NativeMenuBarController
    let main = change == "main"
    let height = main ? 37.0 : 24.0
    let y = main ? 0.0 : -1692.0
    let x = change == "onDisplay" ? 800.0 : -1278.0
    let row = ItemFrame(x: -700, y: y, width: 3008, height: change == "wrongRow" ? 30 : height)
    let display = CGRect(x: row.x, y: y, width: row.width, height: 1692)
    let native = ItemFrame(x: x, y: y, width: 38, height: height)
    let old = ItemFrame(x: change == "shifted" ? x + 1 : x, y: y, width: 38,
      height: change == "sameHeight" ? height : main ? 24 : 37)
    let width = change == "padded" ? 40.0 : 24.0
    let ax = ItemFrame(x: x + (38 - width) / 2, y: y + (height - 24) / 2, width: width, height: 24)
    let raw = RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100,
      bundleIdentifier: "example.source", applicationName: nil, role: "AXMenuBarItem", frame: ax,
      actions: ["AXPress"], metadata: .init(), observedOrder: 0, isOnscreen: false)
    let target = window(frame: native, isOnscreen: false)
    var before = [window(id: change == "duplicate" ? 10 : 11, frame: old, isOnscreen: change == "visible"), target]
    if change == "third" { before.append(window(id: 12, frame: old, isOnscreen: false)) }
    var verified = before.map { StatusWindowState(processIdentifier: 100, windowIdentifier: $0.binding.id,
      frame: $0.frame, isOnscreen: $0.isOnscreen) }
    if change != "missingRow" {
      verified.append(.init(processIdentifier: 200, windowIdentifier: 90,
        frame: ItemFrame(x: 1400, y: y, width: 38, height: row.height), isOnscreen: true, menuBarRow: row))
    }
    let observation = raw.resolvingHiddenOverlap(in: verified)
    #expect(observation.statusWindowIdentifier == nil)
    let item = IdentityAssessor().classify([observation])[0]
    let snapshot = InventorySnapshot(capturedAt: Date(), permission: .granted, items: [item],
      statusWindows: verified, warnings: [], metrics: .init(durationMilliseconds: 1,
        inspectedApplicationCount: 2, sourceItemCount: 1))
    var live = before
    switch change {
    case "missingCopy": live.removeFirst()
    case "newCopy": live.append(window(id: 12, frame: old, isOnscreen: false))
    case "visibleLater": live[0].isOnscreen = true
    case "replacement": live[0].binding = .init(id: 12, pid: 100, bundle: "example.source")
    default: live.reverse()
    }
    let route = Controller.inPlaceActivation(item, window: target,
      concealedSources: change == "unowned" ? [:] : ["example.source": 100],
      boundary: ItemFrame(x: -1240, y: y, width: 3026, height: height), safeFrame: row,
      display: ItemFrame(display), inventory: .init(snapshot: snapshot, before: before),
      live: live, displays: [display])
    let allowed = ["main", "external", "padded"].contains(change)
    #expect((route == .hidden) == allowed)
    if allowed {
      #expect(Controller.preservesProxySelection(original: item, current: item))
      try Controller.validateProxySelection(item, in: snapshot)
      #expect(Controller.Activation.primary.needsPromotion(observation, safeFrame: row))
      let ordered = before.sorted { $0.binding.id < $1.binding.id }
      _ = try await Controller.recheckPromotion(observation, row: ordered, safeFrame: row,
        readFrame: { ax }, readWindows: { live })
      await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        _ = try await Controller.recheckPromotion(observation, row: ordered, safeFrame: row,
          readFrame: { ax }, readWindows: { [target] })
      }
      #expect(Controller.matchingActionWindow(for: observation, in: live)?.binding == target.binding)
      #expect(Controller.matchingStatusWindow(for: observation, in: live) == nil)
      #expect(Controller.promotionSourceStillMatches(target.binding, item: item, before: before, live: live, usingActionBinding: true))
      #expect(!Controller.promotionSourceStillMatches(target.binding, item: item, before: before, live: live))
      #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        try Controller.validateProxySelection(item, in: snapshot, activation: .mouse)
      }
    }
  }

  @Test("Missing optional capture geometry returns no window for app-icon fallback")
  func unavailableCaptureReturnsNil() {
    let source = item()
    #expect(NativeMenuBarController.matchingStatusWindow(for: source, in: []) == nil)
    for unavailable in [nil, ItemFrame(x: .nan, y: 6, width: 24, height: 24)] as [ItemFrame?] {
      #expect(NativeMenuBarController.matchingStatusWindow(for: item(frame: unavailable),
        in: [window()]) == nil)
    }
  }

  @Test("A native match requires current owner, bundle, row overlap, and a source-sized window")
  func rejectsUnsafeCandidates() {
    let candidates = [
      window(pid: 200), window(bundle: "example.other"),
      window(frame: ItemFrame(x: 1250, y: 6, width: 24, height: 24)),
      window(frame: ItemFrame(x: 1200, y: 50, width: 24, height: 24)),
      window(frame: ItemFrame(x: 1100, y: 0, width: 500, height: 500)),
    ]
    for candidate in candidates {
      #expect(NativeMenuBarController.matchingStatusWindow(for: item(), in: [candidate]) == nil)
    }
    #expect(NativeMenuBarController.matchingStatusWindow(for: item(), in: [window()])?.binding.id == 10)
  }

  @Test("Ambiguous native windows are rejected even when one has the saved window ID")
  func rejectsAmbiguousWindows() {
    #expect(NativeMenuBarController.matchingStatusWindow(for: item(),
      in: [window(), window(id: 11)]) == nil)
    #expect(NativeMenuBarController.matchingStatusWindow(for: item(),
      in: [window(isOnscreen: false), window(id: 11, isOnscreen: false)]) == nil)
  }

  @Test("One onscreen duplicate is selected and native action visibility remains enforced")
  func selectsVisibleDuplicate() {
    let hidden = window(isOnscreen: false)
    let visible = window(id: 11)
    #expect(NativeMenuBarController.matchingStatusWindow(for: item(),
      in: [hidden, visible], requiringOnscreen: true)?.binding.id == visible.binding.id)
    #expect(NativeMenuBarController.matchingStatusWindow(for: item(),
      in: [hidden])?.binding.id == hidden.binding.id)
    #expect(NativeMenuBarController.matchingStatusWindow(for: item(),
      in: [hidden], requiringOnscreen: true) == nil)
  }

  @Test("A frozen pointer hit test leaves the main thread free and cannot authorize a late click")
  func blockedPointerProbe() async throws {
    let item = item()
    let gate = DispatchSemaphore(value: 0)
    let window = window()
    let probe = NativeMenuBarController.HitReader(label: "test.pointer", timeout: .seconds(1)) { _ in
      #expect(!Thread.isMainThread)
      _ = gate.wait(timeout: .now() + 5)
      return .matched([window], identifier: nil)
    }
    defer { probe.shutdown(); gate.signal() }
    await #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      _ = try await NativeMenuBarController.verifyHitTarget(item, probe: probe, row: [window])
    }
    gate.signal()
    gate.signal()
    #expect(try await NativeMenuBarController.verifyHitTarget(item, probe: probe, row: [window]) == window.binding)
  }

  @Test("A pointer hit only authorizes the same visible native window at the same position",
    arguments: ["unchanged", "moved", "replaced", "hidden", "ambiguous", "covered", "unreachable"])
  func pointerProbeRevalidation(_ change: String) async throws {
    let item = item()
    let before = window()
    let probe = NativeMenuBarController.HitReader(label: "test.pointer", timeout: .seconds(1)) { _ in
      var window = before
      switch change {
      case "moved": window.frame = ItemFrame(x: 1201, y: 6, width: 24, height: 24)
      case "replaced": window.binding = .init(id: 999, pid: 100, bundle: "example.source")
      case "hidden": window.isOnscreen = false
      case "ambiguous": return .matched([window, window], identifier: nil)
      case "covered": return .covered
      case "unreachable": return .unreachable
      default: break
      }
      return .matched([window], identifier: nil)
    }
    defer { probe.shutdown() }
    do {
      let binding = try await NativeMenuBarController.verifyHitTarget(item, probe: probe, row: [before])
      #expect(change == "unchanged" && binding == before.binding)
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(["moved", "replaced", "hidden", "ambiguous"].contains(change))
    } catch {
      #expect(change == "covered" || change == "unreachable")
    }
  }

  @Test("Only an explicitly absent AX identifier can match an unnamed item")
  func missingHitIdentifier() throws {
    for result in [AXError.noValue, .attributeUnsupported] {
      #expect(try NativeMenuBarController.accessibilityIdentifier(result: result, value: nil) == nil)
    }
    #expect(try NativeMenuBarController.accessibilityIdentifier(result: .success, value: "main" as CFString) == "main")
    for (result, value): (AXError, CFTypeRef?) in [
      (.success, nil), (.success, NSNumber(value: 5)), (.cannotComplete, nil), (.invalidUIElement, nil),
    ] {
      #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        _ = try NativeMenuBarController.accessibilityIdentifier(result: result, value: value)
      }
    }
  }

  @Test("Unsupported optional AX reads preserve direct actions without authorizing pointer hits")
  func optionalActionAttributes() throws {
    typealias Controller = NativeMenuBarController
    for result in [AXError.noValue, .attributeUnsupported, .notImplemented] {
      #expect(Controller.missingOptionalAttribute(result))
      #expect(try Controller.accessibilityIdentifier(result: result, value: nil, inPlace: true) == nil)
    }
    #expect(throws: NativeMenuActionError.inventoryUnavailable) {
      _ = try Controller.accessibilityIdentifier(result: .notImplemented, value: nil)
    }
    for result in [AXError.cannotComplete, .invalidUIElement, .failure, .apiDisabled] {
      #expect(!Controller.missingOptionalAttribute(result))
      #expect(throws: NativeMenuActionError.inventoryUnavailable) {
        _ = try Controller.accessibilityIdentifier(result: result, value: nil, inPlace: true)
      }
    }
  }

  @Test("An AX action needs the same live element, visibility and native window after the window read",
    arguments: ["stable", "detached", "moved", "renamed", "unreadable", "visibility", "ambiguous", "replaced",
      "shifted", "owner"], [true, false])
  func recheckActionAfterWindowRead(_ change: String, visible: Bool) async throws {
    let source = item(identifier: "main", visible: visible)
    let expected = window(isOnscreen: visible)
    // Opaque references only. No AX request or action is sent to either element.
    let original = AXUIElementCreateApplication(getpid())
    let other = AXUIElementCreateSystemWide()
    var windowRead = false, rebound = false, sent = 0, cleanups = 0
    do {
      try await AppModel.deliverActivationOnce(activate: { started in
        let current = try NativeMenuBarController.revalidateActionTarget(source,
          target: original, window: expected, readWindows: {
            windowRead = true
            switch change {
            case "visibility": return [window(isOnscreen: !visible)]
            case "ambiguous": return [expected, window(id: 11, isOnscreen: visible)]
            case "replaced": return [window(id: 11, isOnscreen: visible)]
            case "shifted": return [window(frame: ItemFrame(x: frame.x + 1, y: frame.y, width: 24, height: 24),
              isOnscreen: visible)]
            case "owner": return [window(pid: 200, isOnscreen: visible)]
            default: return [expected]
            }
          }, rebind: {
            #expect(windowRead)
            rebound = true
            if change == "unreadable" { throw AppError.message("AX read failed") }
            let moved = ItemFrame(x: frame.x + 30, y: frame.y, width: frame.width, height: frame.height)
            return (change == "detached" ? other : original, change == "moved" ? moved : frame,
              change == "renamed" ? "sibling" : "main")
          })
        #expect(current.binding == expected.binding)
        started()
        sent += 1
      }, cleanupUndelivered: { cleanups += 1 })
    } catch NativeMenuActionError.inventoryUnavailable {
      #expect(change != "stable")
    }
    #expect(windowRead)
    #expect(rebound == !["visibility", "ambiguous", "replaced", "shifted", "owner"].contains(change))
    #expect(sent == (change == "stable" ? 1 : 0))
    #expect(cleanups == (change == "stable" ? 0 : 1))
  }

  @Test("Hover must leave the same target under the pointer before a single button press",
    arguments: [false, true], ["stable", "replaced", "covered", "unreachable", "renamed", "lost", "gained"])
  func recheckAfterHover(secondary: Bool, change: String) async throws {
    let source = item(identifier: change == "gained" ? nil : "main")
    let before = window()
    let other = window(id: 11)
    let probe = NativeMenuBarController.HitReader(label: "test.hover", timeout: .seconds(1)) { _ in
      switch change {
      case "covered": return .covered
      case "unreachable": return .unreachable
      case "renamed": return .matched([before], identifier: "sibling")
      case "lost": return .matched([before], identifier: nil)
      default: return .matched([change == "replaced" ? other : before], identifier: "main")
      }
    }
    defer { probe.shutdown() }
    let types: [CGEventType] = [.mouseMoved, secondary ? .rightMouseDown : .leftMouseDown,
      secondary ? .rightMouseUp : .leftMouseUp]
    let events = try types.map { type in
      try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
        mouseButton: secondary ? .right : .left))
    }
    var sent: [CGEventType] = []
    var pauses = 0, checks = 0, presses = 0
    do {
      try await NativeMenuBarController.deliverPointerEvents(events, verifyPress: {
        #expect(sent == [.mouseMoved] && pauses == 1)
        checks += 1
        _ = try await NativeMenuBarController.verifyHitTarget(source, probe: probe, row: [before])
      }, send: { event, pressing in
        if pressing { presses += 1 }
        sent.append(event.type)
      }, pause: { pauses += 1 })
      #expect(change == "stable")
    } catch {
      #expect(change != "stable")
    }
    #expect(checks == 1)
    #expect(presses == (change == "stable" ? 1 : 0))
    #expect(sent == (change == "stable" ? types : [.mouseMoved]))
  }

  @Test("An earlier hit cannot authorize a window that changed before the control read")
  func staleHitAfterHover() {
    let target = window()
    let bounds = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
    let current = WindowMetadata(id: 10, pid: 100, frame: bounds, isVisible: true)
    let control = WindowMetadata(id: 20, pid: 150, frame: bounds.offsetBy(dx: 30, dy: 0), isVisible: true)
    #expect(NativeMenuBarController.actionWindowMatches(target, in: [control, current]))
    let hidden = window(isOnscreen: false)
    let hiddenMetadata = WindowMetadata(id: 10, pid: 100, frame: bounds, isVisible: false)
    #expect(NativeMenuBarController.actionWindowMatches(hidden, in: [control, hiddenMetadata]))
    #expect(!NativeMenuBarController.actionWindowMatches(hidden, in: [control, current]))
    let invalid: [[WindowMetadata]] = [
      [], [control], [current, current],
      [.init(id: 11, pid: 100, frame: bounds, isVisible: true)],
      [.init(id: 10, pid: 101, frame: bounds, isVisible: true)],
      [.init(id: 10, pid: 100, frame: bounds.offsetBy(dx: 1, dy: 0), isVisible: true)],
      [.init(id: 10, pid: 100, frame: bounds, isVisible: false)],
    ]
    for metadata in invalid {
      #expect(!NativeMenuBarController.actionWindowMatches(target, in: metadata))
    }
  }

  private func item(frame: ItemFrame? = ItemFrame(x: 1200, y: 6, width: 24, height: 24), identifier: String? = nil,
    visible: Bool = true)
    -> RawSourceItemObservation {
    RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100,
      bundleIdentifier: "example.source", applicationName: "Source", role: "AXMenuBarItem",
      frame: frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(identifierCandidate: identifier),
      observedOrder: 0, isOnscreen: visible, statusWindowIdentifier: 10)
  }

  private func window(id: UInt32 = 10, pid: Int32 = 100, bundle: String = "example.source",
    frame: ItemFrame? = nil, isOnscreen: Bool = true) -> NativeMenuBarController.StatusWindow {
    (.init(id: id, pid: pid, bundle: bundle), frame ?? self.frame, isOnscreen)
  }
}
