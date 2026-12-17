import AppKit
import InventoryIdentityCore
import SwiftUI
import Testing

@testable import TrayNook

@Suite("Drag rendering", .serialized)
@MainActor
struct DragRenderingTests {
  @Test("Settings shows one app per row and fits restored windows as the list changes",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func listAndFit() async throws {
    let fixture = PreviewFixture()
    defer { fixture.close() }
    let model = fixture.model
    model.items = Array(model.items.prefix(12))
    let crowded = SavedLayout(items: (0..<24).map { index in
      SavedItem(id: "example.fixture\(index)", placement: index % 12 < 4 ? .menuBar : index % 12 < 8 ? .dropdown : .alwaysHidden)
    })
    model.layout = crowded
    let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 760, height: 952),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let sizer = SettingsWindowSize(window: window)
    func settings(expanded: Bool) -> some View {
      SettingsView(model: model, detailsExpanded: expanded, windowSize: sizer).id(expanded)
    }
    let host = NSHostingController(rootView: settings(expanded: false))
    window.contentViewController = host
    window.setContentSize(NSSize(width: 760, height: 952))
    window.orderFront(nil)
    try await Task.sleep(for: .milliseconds(450))
    let full = window.frame
    #expect(full.height < 950 && full.width == 760)
    model.message = "A temporary status message.\nThe list should remain in the same window."
    try await Task.sleep(for: .milliseconds(350))
    #expect(window.frame == full)
    model.message = nil
    try await Task.sleep(for: .milliseconds(350))
    #expect(window.frame == full)
    let frames = Dictionary(uniqueKeysWithValues: dragSources(in: host.view).compactMap { source in
      source.identifier.map { ($0.rawValue, host.view.convert(source.bounds, from: source)) }
    })
    #expect(frames.count == 12)
    for frame in frames.values {
      #expect(frame.width > 400 && frame.minX >= 0 && frame.maxX <= full.width)
    }
    let ordered = try (0..<12).map { i in try #require(frames["example.fixture\(i)"]) }
    for (above, below) in zip(ordered, ordered.dropFirst()) {
      #expect(above.minX == below.minX && above.maxX == below.maxX)
      #expect(abs(above.midY - below.midY) >= above.height)
    }
    model.layout = SavedLayout(items: Array(crowded.items.prefix(3)))
    try await Task.sleep(for: .milliseconds(350))
    let compact = window.frame
    #expect(compact.width == full.width && compact.height < full.height)
    #expect(abs(compact.maxY - full.maxY) < 1)
    model.layout = crowded
    try await Task.sleep(for: .milliseconds(350))
    #expect(abs(window.frame.height - full.height) < 1)
    let recorder = ResizeRecorder()
    window.delegate = recorder
    model.selectedTab = 1
    try await Task.sleep(for: .milliseconds(350))
    let permissions = window.frame
    #expect(permissions.height < full.height)
    recorder.checkTransition(from: full.height, to: permissions.height)
    model.selectedTab = 0
    try await Task.sleep(for: .milliseconds(350))
    #expect(abs(window.frame.height - full.height) < 1)
    recorder.checkTransition(from: permissions.height, to: window.frame.height)
    host.rootView = settings(expanded: true)
    try await Task.sleep(for: .milliseconds(450))
    let expanded = window.frame
    recorder.checkTransition(from: full.height, to: expanded.height)
    let screen = try #require(window.screen)
    #expect(expanded.height > full.height && expanded.height <= screen.visibleFrame.height)
    host.rootView = settings(expanded: false)
    try await Task.sleep(for: .milliseconds(350))
    recorder.checkTransition(from: expanded.height, to: window.frame.height)
    #expect(abs(window.frame.height - full.height) < 1)
    #expect(window.frame.width == full.width)
    for display in NSScreen.screens {
      sizer.prepareToShow(on: display)
      try await Task.sleep(for: .milliseconds(150))
      #expect(window.screen == display)
      #expect(display.visibleFrame.insetBy(dx: -1, dy: -1).contains(window.frame))
      let placed = window.frame
      sizer.prepareToShow(on: display)
      #expect(window.frame == placed)
    }
  }

  @Test("Clicking an app name selects without dragging and Down commits one reorder",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func clickAndReorder() async throws {
    let fixture = PreviewFixture()
    defer { fixture.close() }
    let model = fixture.model
    let original = model.layout
    let session = PreviewDragSession()
    let host = NSHostingView(rootView: SettingsScrollView {
      LayoutPreviewView(model: model, drag: session)
    }.frame(width: 760, height: 510))
    let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 760, height: 510),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { session.cancel(); window.close() }
    window.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .milliseconds(150))
    let source = try #require(dragSources(in: host).first { $0.identifier?.rawValue == "example.fixture0" })
    let point = source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
    try #require(host.hitTest(point) === source)
    // All events are local to the fixture window. All items are in Dropdown, so a
    // vertical move exercises the editor without asking macOS to move an item.
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      window.sendEvent(event)
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(session.key == nil && model.layout == original && !model.undoManager.canUndo)
    #expect(window.firstResponder === session.keyboardTarget)
    let arrow = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
      characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
    window.sendEvent(arrow)
    try await Task.sleep(for: .milliseconds(100))
    try #require(model.layout.items.prefix(2).map(\.id) == ["example.fixture1", "example.fixture0"])
    #expect(model.undoManager.canUndo && !model.busy)
    model.undoManager.undo()
    #expect(model.layout == original && !model.busy)
  }

  // GUI session required. Records main-thread layout cost, not display FPS:
  // TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --filter DragRenderingTests
  @Test("Measure preview pointer and slot rendering costs",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func previewSlotCrossings() async throws {
    let fixture = PreviewFixture()
    defer { fixture.close() }
    let model = fixture.model
    let session = PreviewDragSession()
    let image = try #require(NSImage(systemSymbolName: "app", accessibilityDescription: nil))
    let host = LayoutCountingHost(rootView: SettingsScrollView {
      LayoutPreviewView(model: model, drag: session)
        .overlay(alignment: .topLeading) { PreviewFloatingIcon(pointer: session.pointer, image: image) }
    }.frame(width: 760, height: 600))
    let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 760, height: 600),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { session.cancel(); window.close() }
    window.orderFront(nil)
    try await Task.sleep(for: .milliseconds(200))
    host.layoutSubtreeIfNeeded()
    #expect(session.begin("example.fixture0", layout: model.layout) { _, _, _ in
      Issue.record("Benchmark must not save the draft"); return false
    })
    var pointerRenderTimes: [Double] = []
    host.layoutCount = 0
    for tick in 0..<120 {
      let start = ContinuousClock.now
      session.pointer.location = CGPoint(x: 150 + tick, y: 150)
      host.layoutSubtreeIfNeeded()
      let components = start.duration(to: .now).components
      pointerRenderTimes.append(Double(components.seconds) + Double(components.attoseconds) / 1e18)
      try await Task.sleep(for: .milliseconds(8))
    }
    let pointerSorted = pointerRenderTimes.sorted()
    print("PREVIEW_POINTER_RENDER: median=\(pointerSorted[60] * 1000)ms, p95=\(pointerSorted[114] * 1000)ms, host layouts=\(host.layoutCount)")
    host.layoutCount = 0
    var renderTimes: [Double] = []
    for tick in 0..<120 {
      let start = ContinuousClock.now
      session.pointer.location = CGPoint(x: 150 + tick % 400, y: 150)
      session.move(to: .dropdown, before: "example.fixture\(tick % 23 + 1)")
      host.layoutSubtreeIfNeeded()
      let components = start.duration(to: .now).components
      renderTimes.append(Double(components.seconds) + Double(components.attoseconds) / 1e18)
      try await Task.sleep(for: .milliseconds(8))
    }
    let sorted = renderTimes.sorted()
    print("PREVIEW_RENDER: 24 icons / 120 slot crossings: median=\(sorted[60] * 1000)ms, p95=\(sorted[114] * 1000)ms, max=\(sorted.last! * 1000)ms, host layouts=\(host.layoutCount)")
    #expect(session.draft != model.layout)
    #expect(session.draft?.items.count == model.layout.items.count)
    session.cancel()
    #expect(session.draft == nil)
    #expect(model.layout.items.first?.id == "example.fixture0")
  }

  @Test("Menu Bar preview keeps physical order and drop direction in RTL interfaces",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func menuBarPhysicalDirection() async throws {
    let fixture = PreviewFixture()
    defer { fixture.close() }
    let model = fixture.model
    model.layout = SavedLayout(items: [SavedItem(id: "example.fixture0"), SavedItem(id: "example.fixture1")])
    let original = model.layout
    for direction in [LayoutDirection.leftToRight, .rightToLeft] {
      let session = PreviewDragSession()
      let host = NSHostingView(rootView: LayoutPreviewView(model: model, drag: session)
        .environment(\.layoutDirection, direction))
      let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 760, height: 600),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = host
      defer { session.cancel(); window.close() }
      window.orderFront(nil)
      try await Task.sleep(for: .milliseconds(100))
      host.layoutSubtreeIfNeeded()
      let sources = dragSources(in: host)
      let first = try #require(sources.first { $0.identifier?.rawValue == "example.fixture0" })
      let second = try #require(sources.first { $0.identifier?.rawValue == "example.fixture1" })
      let firstFrame = host.convert(first.bounds, from: first)
      let secondFrame = host.convert(second.bounds, from: second)
      #expect(firstFrame.width > 0 && secondFrame.width > 0)
      #expect(firstFrame.maxY <= secondFrame.minY,
        "Menu Bar order must remain top-to-bottom in \(direction).")

      let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown,
        location: second.convert(CGPoint(x: second.bounds.maxX - 5, y: second.bounds.midY), to: nil),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      let moved = try #require(NSEvent.mouseEvent(with: .leftMouseDragged,
        location: first.convert(CGPoint(x: first.bounds.maxX - 1, y: first.bounds.maxY - 2), to: nil),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
      // Deliver only to our synthetic source view; no input is posted to macOS.
      second.mouseDown(with: down)
      second.mouseDragged(with: moved)
      let position = try #require(session.screenToPreview?(window.convertPoint(toScreen: moved.locationInWindow)))
      #expect(session.pointer.location == position)
      #expect(session.draft?.items.map(\.id) == ["example.fixture1", "example.fixture0"])
      session.cancel()
      #expect(model.layout == original)
    }
  }

  private func dragSources(in view: NSView) -> [PreviewDragSource.DragView] {
    let source = (view as? PreviewDragSource.DragView).map { [$0] } ?? []
    return source + view.subviews.flatMap { dragSources(in: $0) }
  }

  @Test("Pointer motion keeps resting detail rows unchanged",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func restingRows() async throws {
    NSApplication.shared.setActivationPolicy(.accessory)
    let pointer = DetailReorderPointer()
    let probe = RenderProbe()
    let content = VStack(spacing: 8) {
      ForEach(0..<24) { index in
        HStack {
          Text("Fixture \(index)")
          Spacer()
          Button("Menu Bar") {}
          RenderWitness(probe: probe, index: index).frame(width: 1, height: 1)
        }
        .frame(height: 44)
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin in
          probe.positions[index] = origin
          probe.geometryUpdates[index, default: 0] += 1
        }
        .modifier(DetailReorderRow(pointer: pointer, dragged: index == 0))
      }
    }
    let host = LayoutCountingHost(rootView: content)
    let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 500, height: 800),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    window.orderFront(nil)
    try await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded()
    probe.updates = [:]
    probe.geometryUpdates = [:]
    let initialPosition = probe.positions[0]
    host.layoutCount = 0
    let start = ContinuousClock.now
    for offset in 1...120 {
      pointer.offset = CGFloat(offset)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(2))
    }
    let duration = start.duration(to: .now)
    let restingUpdates = probe.updates.filter { $0.key != 0 }.values.reduce(0, +)
    print("DETAIL_RENDER: 120 pointer updates / 24 rows: \(duration), resting view updates=\(restingUpdates), dragged geometry updates=\(probe.geometryUpdates[0, default: 0]), host layouts=\(host.layoutCount)")
    #expect(probe.geometryUpdates[0, default: 0] > 0)
    let initialY = try #require(initialPosition?.y)
    let finalY = try #require(probe.positions[0]?.y)
    #expect(abs(finalY - initialY - 120) < 0.5)
    #expect(probe.geometryUpdates.filter { $0.key != 0 }.values.reduce(0, +) == 0)
    #expect(restingUpdates == 0)
  }
}

@MainActor
private final class PreviewFixture {
  let model: AppModel
  private let launcher: NSStatusItem
  private let native: NativeMenuBarController
  private let keys: [String]
  private let previous: [String: Any]

  init() {
    NSApplication.shared.setActivationPolicy(.accessory)
    let defaults = UserDefaults.standard
    keys = ["TrayNookLauncher", "TrayNook.HiddenBoundary"].flatMap { name in
      ["NSStatusItem Preferred Position \(name)", "NSStatusItem Visible \(name)", "NSStatusItem VisibleCC \(name)"]
    }
    previous = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
      defaults.object(forKey: key).map { (key, $0) }
    })
    launcher = NSStatusBar.system.statusItem(withLength: 0)
    launcher.isVisible = false
    native = NativeMenuBarController(launcher: launcher)
    model = AppModel(native: native, store: nil)
    model.permissionGranted = true
    model.scanComplete = true
    model.layout = SavedLayout(rowCapacity: 10, items: (0..<24).map {
      SavedItem(id: "example.fixture\($0)", placement: .dropdown)
    })
    model.items = IdentityAssessor().classify((0..<24).map { index in
      RawSourceItemObservation(runtimeID: "fixture\(index)", processIdentifier: 100,
        bundleIdentifier: "example.fixture\(index)", applicationName: "Fixture \(index)",
        role: "AXMenuBarItem", frame: ItemFrame(x: 1200, y: 0, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(identifierCandidate: "fixture"),
        observedOrder: index)
    })
  }

  func close() {
    native.remove()
    NativeMenuBarController.removePreservingPosition(launcher)
    let defaults = UserDefaults.standard
    for key in keys {
      if let value = previous[key] { defaults.set(value, forKey: key) }
      else { defaults.removeObject(forKey: key) }
    }
    defaults.synchronize()
  }
}

@MainActor
private final class RenderProbe {
  var updates: [Int: Int] = [:]
  var geometryUpdates: [Int: Int] = [:]
  var positions: [Int: CGPoint] = [:]
}

private struct RenderWitness: NSViewRepresentable {
  let probe: RenderProbe
  let index: Int

  func makeNSView(context: Context) -> NSView { NSView() }
  func updateNSView(_ view: NSView, context: Context) {
    probe.updates[index, default: 0] += 1
  }
}

@MainActor
private final class LayoutCountingHost<Content: View>: NSHostingView<Content> {
  var layoutCount = 0
  override func layout() {
    layoutCount += 1
    super.layout()
  }
}
