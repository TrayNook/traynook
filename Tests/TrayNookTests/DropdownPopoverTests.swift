import AppKit
import SwiftUI
import Testing

@testable import TrayNook

@Suite("Dropdown popover geometry", .serialized)
@MainActor
struct DropdownPopoverTests {
  @Test("Keyboard and accessibility entry focus the gear; pointer entry leaves it unfocused")
  func activationIntent() {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      #expect(!AppDelegate.focusesDropdownSettings(for: type, voiceOver: false))
      #expect(AppDelegate.focusesDropdownSettings(for: type, voiceOver: true))
    }
    #expect(AppDelegate.focusesDropdownSettings(for: .keyDown, voiceOver: false))
    #expect(AppDelegate.focusesDropdownSettings(for: nil, voiceOver: false))
  }

  // Real keyboard ownership needs NSApplication.run and is checked by the packaged smoke test.

  @Test("A background launch can gain focus only after the dropdown is visible")
  func delayedActivation() async {
    let start = ContinuousClock.now
    var elapsed = Duration.zero
    var steps: [String] = []
    let active = await NSPopover.presentDropdown(shouldPresent: { true }, size: { steps.append("size") },
      show: { steps.append("show") }, focus: {
        steps.append("focus")
        return await NSPopover.waitForDropdownFocus(ownsKeyboard: {
          steps.contains("show") && elapsed >= .milliseconds(350)
        }, shouldPresent: { true }, now: { start.advanced(by: elapsed) }, pause: { elapsed += .milliseconds(10) })
      })
    #expect(active)
    #expect(steps == ["size", "show", "focus"])
    #expect(elapsed == .milliseconds(350))
  }

  @Test("An invalidated, cancelled or expired launcher request never presents late",
    arguments: ["superseded", "cancelled", "expired"])
  func staleActivation(_ reason: String) async {
    let start = ContinuousClock.now
    var elapsed = Duration.zero
    // The old window can become key on the same turn another app takes
    // over. Its focus must not make an obsolete presentation successful.
    let active = await NSPopover.waitForDropdownFocus(ownsKeyboard: {
      reason == "superseded" && elapsed > .zero
    },
      shouldPresent: { reason != "superseded" || elapsed == .zero }, now: { start.advanced(by: elapsed) },
      pause: {
        elapsed += .milliseconds(10)
        if reason == "cancelled" { throw CancellationError() }
      })
    #expect(!active)
    #expect(elapsed == (reason == "expired" ? .seconds(1) : .milliseconds(10)))
  }

  @Test("A delayed main loop checks the current window's focus before timing out",
    arguments: ["focused", "unfocused", "superseded"])
  func delayedFocusObservation(_ outcome: String) async {
    let start = ContinuousClock.now
    var elapsed = Duration.zero
    let focused = await NSPopover.waitForDropdownFocus(ownsKeyboard: {
      elapsed > .zero && outcome != "unfocused"
    }, shouldPresent: {
      elapsed == .zero || outcome != "superseded"
    }, now: { start.advanced(by: elapsed) }, pause: {
      // The first event-loop turn after showing a cold SwiftUI view can
      // deliver activation and run past the deadline before the poll resumes.
      elapsed += .milliseconds(1200)
    })
    #expect(focused == (outcome == "focused"))
    #expect(elapsed == .milliseconds(1200))
  }

  @Test("A closed dropdown cannot claim a replacement window's delayed focus")
  func replacedWhileWaitingForKeyWindow() async {
    var presentation = 1
    var shows = 0
    let presented = await NSPopover.presentDropdown(shouldPresent: { presentation == 1 },
      size: {}, show: { shows += 1 }, focus: {
        await Task.yield()
        presentation = 2
        return true
      })
    #expect(!presented)
    #expect(shows == 1)
  }

  @Test("A replaced Dropdown request stops at the next presentation step",
    arguments: ["before", "size", "show", "focus", "failedFocus", "current"])
  func interruptedPresentation(_ event: String) async {
    var current = event != "before"
    var steps: [String] = []
    func step(_ name: String) {
      steps.append(name)
      if event == name { current = false }
    }
    let presented = await NSPopover.presentDropdown(shouldPresent: { current }, size: { step("size") },
      show: { step("show") }, focus: { step("focus"); return event != "failedFocus" })
    let expected = ["before": 0, "size": 1, "show": 2][event] ?? 3
    #expect(steps == Array(["size", "show", "focus"].prefix(expected)))
    #expect(presented == (event == "current"))
  }

  @Test("Escape down and repeats stay local until release dismisses the dropdown")
  func escapeRelease() throws {
    var session = DropdownEscapeSession()
    #expect(session.handle(try keyEvent(.keyDown), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyDown, repeats: true), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyDown, repeats: true), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .dismiss)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .consume)
  }

  @Test("Escape ignores other windows and a closed session cannot dismiss on a stale release")
  func escapeOwnershipAndReset() throws {
    var session = DropdownEscapeSession()
    #expect(session.handle(try keyEvent(.keyDown, keyCode: 36), ownsKeyboard: true) == .pass)
    #expect(session.handle(try keyEvent(.keyDown), ownsKeyboard: false) == .pass)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyDown), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: false) == .pass)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyDown), ownsKeyboard: true) == .consume)
    session.reset()
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .consume)
  }

  @Test("Holding Escape across a focus change cannot close the next dropdown",
    arguments: ["opened", "reopened", "refocused"])
  func inheritedEscapeRepeat(_ transition: String) throws {
    var session = DropdownEscapeSession()
    if transition != "opened" {
      #expect(session.handle(try keyEvent(.keyDown), ownsKeyboard: true) == .consume)
      if transition == "reopened" {
        session.reset()
      } else {
        #expect(session.handle(try keyEvent(.keyDown, repeats: true), ownsKeyboard: false) == .pass)
      }
    }
    #expect(session.handle(try keyEvent(.keyDown, repeats: true), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyDown), ownsKeyboard: true) == .consume)
    #expect(session.handle(try keyEvent(.keyUp), ownsKeyboard: true) == .dismiss)
  }

  @Test("Dropdown stays onscreen when its content changes on reopen",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_DROPDOWN_GEOMETRY"] == "1"))
  func staysInsideScreenEdges() async throws {
    NSApplication.shared.setActivationPolicy(.accessory)
    let screens = NSScreen.screens
    try #require(!screens.isEmpty, "This regression requires a macOS GUI session.")
    let popover = NSPopover()
    popover.animates = false
    defer { popover.close() }

    for screen in screens {
      let available = screen.visibleFrame
      let anchor = NSWindow(contentRect: CGRect(x: available.minX, y: available.maxY - 24,
        width: 24, height: 24), styleMask: [.borderless], backing: .buffered, defer: false)
      anchor.isReleasedWhenClosed = false
      defer { anchor.close() }
      let view = NSView(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
      anchor.contentView = view
      anchor.orderFront(nil)

      for x in [available.maxX - 320, available.minX + 12] {
        anchor.setFrameOrigin(CGPoint(x: x, y: available.maxY - 24))
        for width in [CGFloat(180), 460, 684, 180] where width <= available.width - 40 {
          await popover.showDropdown(content: content(width: width), relativeTo: view)
          let window = try #require(popover.contentViewController?.view.window)
          let initialFrame = window.frame
          try await Task.sleep(for: .milliseconds(100))
          let settledFrame = window.frame

          for frame in [initialFrame, settledFrame] {
            #expect(frame.minX >= available.minX - 0.5,
              "Dropdown width \(width), anchor \(x): \(frame) crosses the left screen edge \(available).")
            #expect(frame.maxX <= available.maxX + 0.5,
              "Dropdown width \(width), anchor \(x): \(frame) crosses the right screen edge \(available).")
          }
          #expect(abs(popover.contentSize.width - width) < 0.5)
          popover.close()
        }
      }
    }
  }

  private func content(width: CGFloat) -> some View {
    VStack {
      ScrollView {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 8),
          count: max(1, Int((width - 20) / 44))), spacing: 8) {
          ForEach(0..<20) { _ in
            Image(systemName: "gearshape").frame(width: 34, height: 34)
          }
        }
      }.frame(height: 88)
    }
    .padding(12)
    .frame(width: width)
  }

  private func keyEvent(_ type: NSEvent.EventType, keyCode: UInt16 = 53, repeats: Bool = false) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
      windowNumber: 0, context: nil, characters: keyCode == 53 ? "\u{1b}" : "\r",
      charactersIgnoringModifiers: keyCode == 53 ? "\u{1b}" : "\r", isARepeat: repeats, keyCode: keyCode))
  }
}
