import AppKit
import SwiftUI
import Testing

@testable import TrayNook

@Suite("Settings interactions", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct SettingsInteractionTests {
  @Test("General section headers toggle from the label, chevron and trailing space")
  func disclosures() async throws {
    let fixture = PreviewFixture()
    defer { fixture.close() }
    let update = try UpdateFixture()
    defer { update.clean() }
    let updates = update.controller(automaticChecksAllowed: false)
    defer { updates.stop() }
    let release = try update.release()
    await updates.waitForRestoration()
    try await updates.stageArchive(at: update.archive, release: release)

    NSApp.finishLaunching()
    let model = fixture.model
    model.selectedTab = 2
    model.screenRecordingGranted = true
    let window = NSWindow(contentRect: CGRect(x: 60, y: 60, width: 800, height: 760),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let size = SettingsWindowSize(window: window)
    window.contentViewController = NSHostingController(rootView: SettingsView(model: model,
      updates: updates, windowSize: size))
    window.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .milliseconds(300))

    let diagnostics = (L("Diagnostics"), L("Copy Diagnostics"))
    let about = (L("About TrayNook"), "© 2026 Suren Khorenyan · MIT License")
    let notes = (L("Release notes"), release.notes)
    for (title, content) in [diagnostics, about, notes] {
      #expect(element(content) == nil)
      try await click(title, offset: 40, in: window)
      #expect(element(content) != nil, "Clicking the label did not expand \(title)")
      try await click(title, offset: 5, in: window)
      #expect(element(content) == nil, "Clicking the chevron did not collapse \(title)")
      try await click(title, offset: 350, in: window)
      #expect(element(content) != nil, "Clicking the empty part of \(title) did not expand it")
      try await click(title, offset: 40, in: window)
      #expect(element(content) == nil)
    }

    // Open the lower section first so the next header stays in the viewport.
    try await click(about.0, offset: 40, in: window)
    try await click(diagnostics.0, offset: 40, in: window)
    #expect(element(diagnostics.1) != nil)
    #expect(element(about.1) != nil)
  }

  // Read only our own process, on the main actor. AXPress alone would bypass pointer hit testing.
  private func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(node, key as CFString, &value)
    return value
  }

  private func element(_ label: String) -> AXUIElement? {
    let app = AXUIElementCreateApplication(getpid())
    var queue = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    // A locked session can return AXApplication as its own window and child.
    var visited: Set<AXUIElement> = [app]
    var index = 0
    while index < queue.count {
      let node = queue[index]
      index += 1
      guard visited.insert(node).inserted else { continue }
      guard visited.count <= 1024 else {
        Issue.record("Settings Accessibility traversal exceeded 1024 elements")
        return nil
      }
      if [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains(where: {
        attribute(node, $0) as? String == label
      }) { return node }
      queue += attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    return nil
  }

  private func click(_ title: String, offset: CGFloat, in window: NSWindow) async throws {
    let node = try #require(element(title), "Missing \(title). This test requires an unlocked macOS desktop.")
    let position = try #require(attribute(node, kAXPositionAttribute))
    let size = try #require(attribute(node, kAXSizeAttribute))
    try #require(CFGetTypeID(position) == AXValueGetTypeID() && CFGetTypeID(size) == AXValueGetTypeID())
    var origin = CGPoint.zero
    var extent = CGSize.zero
    try #require(AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin))
    try #require(AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &extent))
    let top = try #require(NSScreen.screens.first).frame.maxY
    let point = window.convertPoint(fromScreen: CGPoint(x: origin.x + offset, y: top - origin.y - extent.height / 2))
    try #require(window.contentLayoutRect.contains(point), "Offscreen \(title)")
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      window.sendEvent(event)
    }
    try await Task.sleep(for: .milliseconds(300))
  }
}
