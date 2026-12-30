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
    for name in ["Source", "Sample App", "Sample + Tools"] {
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
    for mode in [Activation.primary, .secondary] {
      #expect(!mode.usesMouse)
      #expect(mode.action(in: ["AXRaise"]) == nil)
    }
    for mode in [Activation.mouse, .secondaryMouse] {
      #expect(mode.usesMouse && mode.action(in: both) == nil)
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
    let allowed = NativeMenuBarController.canActivateInPlace(items[0], window: target, concealedSources: owners,
      boundary: ItemFrame(x: change == "wrongSide" ? -1200 : -1010, y: 6, width: 2050, height: 24),
      safeFrame: ItemFrame(x: 0, y: change == "anotherRow" ? -900 : 0, width: 1728, height: 37),
      display: ItemFrame(x: 0, y: 0, width: 1728, height: 1117))
    #expect(allowed == (change == "single" || change == "siblings"))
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
