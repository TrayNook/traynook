import AppKit
import Testing

@testable import TrayNook

@Suite("Native display changes", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct DisplayChangeTests {
  @Test("A screen notification does not reveal or remove the native boundary")
  func screenNotificationPreservesBoundary() {
    let controls = StatusBarFixture()
    let native = controls.native
    defer { controls.close() }
    #expect(native.verifyDisplayChangeBehavior(),
      "An expanded boundary, selected handoff, and invalidated operation must survive screen changes.")
    native.reveal(keepBoundaryVisible: true)
    var reveals = 0
    native.onReveal = { reveals += 1 }
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    #expect(reveals == 0)
    #expect(native.hasVisibleBoundary)
  }
}
