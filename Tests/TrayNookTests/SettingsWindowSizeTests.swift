import AppKit
import Testing

@testable import TrayNook

@Suite("Settings window sizing")
struct SettingsWindowSizeTests {
  @Test("An automatic resize progresses steadily and a newer request can reverse it",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  @MainActor func resizeTransition() async throws {
    NSApplication.shared.setActivationPolicy(.accessory)
    let window = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 760, height: 640),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let recorder = ResizeRecorder()
    window.delegate = recorder
    let sizer = SettingsWindowSize(window: window)
    window.orderFront(nil)
    func request(_ content: CGFloat) {
      sizer.update(SettingsHeight(root: 640, viewport: 540, document: content - 100))
    }
    request(640)
    try await Task.sleep(for: .milliseconds(300))
    let start = window.frame
    recorder.frames = []
    request(420)
    try await Task.sleep(for: .milliseconds(350))
    let small = window.frame
    let shrinking = recorder.frames
    #expect(abs(small.height - start.height + 220) < 1)
    #expect(shrinking.allSatisfy { abs($0.maxY - start.maxY) < 1 && $0.width == start.width })
    #expect(zip(shrinking, shrinking.dropFirst()).allSatisfy { $0.height >= $1.height })
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      #expect(shrinking.contains { $0.height < start.height && $0.height > small.height })
    }
    recorder.frames = []
    request(640)
    try await Task.sleep(for: .milliseconds(70))
    request(400)
    try await Task.sleep(for: .milliseconds(350))
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      #expect(recorder.frames.allSatisfy { $0.height < start.height },
        "A rapid tab switch should redirect the resize before it reaches the abandoned height.")
    }
    #expect(abs(window.frame.height - start.height + 240) < 1)
    #expect(abs(window.frame.maxY - start.maxY) < 1)
    request(640)
    try await Task.sleep(for: .milliseconds(2))
    request(400)
    try await Task.sleep(for: .milliseconds(350))
    #expect(abs(window.frame.height - start.height + 240) < 1)
  }

  @Test("An autosaved position on another display is replaced, and a local position is preserved")
  @MainActor func displayPlacement() {
    let active = CGRect(x: -1600, y: 40, width: 1600, height: 1100)
    let old = CGRect(x: 900, y: 200, width: 760, height: 680)
    let moved = SettingsWindowSize.openingFrame(old, content: 652, chrome: 28, visible: active)
    #expect(moved == CGRect(x: -1180, y: 250, width: 760, height: 680))
    let local = moved.offsetBy(dx: 160, dy: 110)
    #expect(SettingsWindowSize.openingFrame(local, content: 652, chrome: 28, visible: active) == local)
    let above = CGRect(x: 100, y: 1300, width: 1366, height: 730)
    let large = CGRect(x: -1590, y: 100, width: 1550, height: 950)
    let limited = SettingsWindowSize.openingFrame(large, content: 1500, chrome: 28, visible: above)
    #expect(above.contains(limited) && limited.width == above.width && limited.height <= above.height)
    let partial = CGRect(x: -480, y: 100, width: 760, height: 680)
    #expect(SettingsWindowSize.openingFrame(partial, content: 652, chrome: 28, visible: active).maxX == 0)
  }

  @Test("Natural height is independent of the current viewport and ignores unfinished layouts")
  func measurement() {
    #expect(SettingsHeight(root: 940, viewport: 800, document: 420.5).preferred == 561)
    #expect(SettingsHeight(root: 440, viewport: 300, document: 420.5).preferred == 561)
    #expect(SettingsHeight(root: 440, viewport: 300, document: 420, dragging: true).preferred == nil)
    #expect(SettingsHeight(root: 440).preferred == nil)
  }

  @Test("Transient feedback borrows viewport space without resizing Settings")
  func transientMessage() {
    var measured = SettingsHeight(root: 650, viewport: 500, document: 380)
    let before = measured.preferred
    measured.viewport -= 48
    SettingsHeight.reduce(value: &measured, nextValue: { SettingsHeight(transient: 48) })
    #expect(measured.preferred == before)
  }

  @Test("Drag scrolling is limited to the viewport edges and stops outside the list")
  @MainActor func dragScrolling() {
    let visible = CGRect(x: 0, y: 120, width: 600, height: 300)
    func step(_ y: CGFloat, x: CGFloat = 100) -> CGFloat {
      PreviewEdgeScroll.step(at: CGPoint(x: x, y: y), visible: visible)
    }
    #expect(step(120) == -12)
    #expect(step(138) == -6)
    #expect(step(200) == 0)
    #expect(step(402) == 6)
    #expect(step(420) == 12)
    #expect(step(120, x: -1) == 0)
    #expect(step(460) == 0)
  }

  @Test("Fitting preserves width and top edge, then limits growth to the usable display")
  @MainActor func fit() {
    let screen = CGRect(x: -1600, y: 40, width: 1600, height: 1100)
    let restored = CGRect(x: -1300, y: 80, width: 876, height: 980)
    let compact = SettingsWindowSize.fittedFrame(restored, content: 530, chrome: 28, visible: screen)
    #expect(compact == CGRect(x: -1300, y: 502, width: 876, height: 558))
    let expanded = SettingsWindowSize.fittedFrame(compact, content: 2800, chrome: 28, visible: screen)
    #expect(expanded == CGRect(x: -1300, y: 52, width: 876, height: 1076))
    let minimum = SettingsWindowSize.fittedFrame(compact, content: 150, chrome: 28, visible: screen)
    #expect(minimum.height == SettingsWindowSize.minimumHeight + 28)
    #expect(minimum.maxY == compact.maxY)
  }
}

@MainActor
final class ResizeRecorder: NSObject, NSWindowDelegate {
  var frames: [CGRect] = []
  func windowDidResize(_ notification: Notification) {
    if let window = notification.object as? NSWindow { frames.append(window.frame) }
  }

  func checkTransition(from start: CGFloat, to end: CGFloat) {
    let heights = [start] + frames.map(\.height) + [end]
    print("SETTINGS_RESIZE: \(start) -> \(end), \(frames.count) window updates")
    #expect(zip(heights, heights.dropFirst()).allSatisfy { a, b in start < end ? a <= b : a >= b })
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      #expect(heights.contains { $0 > min(start, end) && $0 < max(start, end) })
    }
    frames.removeAll()
  }
}
