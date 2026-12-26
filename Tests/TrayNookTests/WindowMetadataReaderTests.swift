import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Targeted window metadata")
struct WindowMetadataTests {
  @Test("Targeted dictionaries retain offscreen controls and omit missing or invalid IDs")
  func decodeTargetedWindows() {
    let offscreen = CGRect(x: -2000, y: 0, width: 2578, height: 37)
    let dictionaries: [[String: Any]] = [
      dictionary(id: 20, frame: CGRect(x: 1500, y: 0, width: 38, height: 37), visible: true),
      dictionary(id: 10, frame: offscreen, visible: false),
      dictionary(id: 30, frame: CGRect(x: 0, y: 0, width: 0, height: 37), visible: true),
      dictionary(id: 99, frame: offscreen, visible: false),
    ]
    let result = WindowMetadata.decode(dictionaries as [NSDictionary], requestedIDs: [10, 20, 30, 40])
    #expect(result.map(\.id) == [20, 10])
    #expect(result.first { $0.id == 10 }?.frame == offscreen)
    #expect(result.first { $0.id == 10 }?.isVisible == false)
    #expect(result.first { $0.id == 20 }?.pid == 100)
    #expect(WindowMetadata.read(ids: []).isEmpty)
  }

  @Test("Missing visibility means offscreen, but invalid visibility or owner cannot authorize a window")
  func rejectsInvalidMetadata() {
    var window = dictionary(id: 1, frame: CGRect(x: 0, y: 0, width: 20, height: 22), visible: false)
    window.removeValue(forKey: kCGWindowIsOnscreen as String)
    #expect(WindowMetadata.decode([window as NSDictionary], requestedIDs: [1]).first?.isVisible == false)
    window[kCGWindowIsOnscreen as String] = 1
    #expect(WindowMetadata.decode([window as NSDictionary], requestedIDs: [1]).isEmpty)
    window[kCGWindowIsOnscreen as String] = true
    window[kCGWindowOwnerPID as String] = Int(Int32.max) + 1
    #expect(WindowMetadata.decode([window as NSDictionary], requestedIDs: [1]).isEmpty)
  }

  @Test("A changed source window or visibility invalidates the snapshot")
  @MainActor
  func sourceWindowBindings() {
    func source(window: UInt32?, onscreen: Bool? = nil) -> ClassifiedSourceItem {
      IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "100:fixture", processIdentifier: 100,
        bundleIdentifier: "example.fixture", applicationName: "Fixture", role: "AXMenuBarItem",
        frame: ItemFrame(x: -100, y: 0, width: 24, height: 24), actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: onscreen,
        statusWindowIdentifier: window)])[0]
    }
    let frame = CGRect(x: -100, y: 0, width: 24, height: 24)
    let original = WindowMetadata(id: 10, pid: 100, frame: frame, isVisible: false)
    let visible = WindowMetadata(id: 10, pid: 100, frame: frame.insetBy(dx: -8, dy: -4), isVisible: true)
    let replaced = WindowMetadata(id: 10, pid: 200, frame: frame, isVisible: false)
    let bound = source(window: 10)
    #expect(NativeMenuBarController.windowBindingRefusal(of: [source(window: nil)], in: []) == nil)
    #expect(NativeMenuBarController.windowBindingRefusal(of: [bound], in: [original]) == nil)
    #expect(NativeMenuBarController.windowBindingRefusal(of: [bound], in: []) == .init(.windowMissing))
    #expect(NativeMenuBarController.windowBindingRefusal(of: [bound], in: [replaced]) == .init(.ownerChanged))
    #expect(NativeMenuBarController.windowBindingRefusal(of: [bound], in: [original, original]) == .init(.windowAmbiguous))
    let onscreen = source(window: 10, onscreen: true)
    #expect(NativeMenuBarController.windowBindingRefusal(of: [onscreen], in: [visible]) == nil)
    #expect(NativeMenuBarController.windowBindingRefusal(of: [onscreen], in: [original])
      == .init(visibilityChange: .becameOffscreen, bundleIdentifier: "example.fixture"))
    #expect(NativeMenuBarController.windowBindingRefusal(of: [source(window: 10, onscreen: false)],
      in: [visible]) == .init(visibilityChange: .becameOnscreen, bundleIdentifier: "example.fixture"))
  }

  private func dictionary(id: UInt32, frame: CGRect, visible: Bool) -> [String: Any] {
    [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: NSNumber(value: Int32(100)),
     kCGWindowBounds as String: frame.dictionaryRepresentation, kCGWindowIsOnscreen as String: visible]
  }
}

@Suite("Bounded background window reader", .serialized)
@MainActor
struct WindowMetadataReaderTests {
  @Test("A safety reveal cannot strand the next read behind a blocked metadata call")
  func invalidatedBlockedReadDoesNotStrandNextRead() async throws {
    let probe = BlockingWindowLoad()
    let reader = WindowMetadataReader(timeout: .milliseconds(50), load: probe.load)
    defer { reader.shutdown(); probe.release(3) }
    let old = Task { await reader.read([1]) }
    try await waitUntil { probe.calls == [[1]] }
    reader.cancelAll()
    #expect(await old.value == nil)
    var finished = false
    let current = Task {
      let result = await reader.read([2])
      finished = true
      return result
    }
    try await waitUntil { finished }
    #expect(await current.value == nil)
    #expect(probe.calls == [[1]], "A logical timeout must not start another physical call.")
  }

  @Test("Active and queued reads expire without overlapping loads, then recover after the physical call returns")
  func blockedReadsExpireAndRecover() async throws {
    let probe = BlockingWindowLoad()
    let reader = WindowMetadataReader(load: probe.load)
    defer { reader.shutdown(); probe.release(3) }
    var firstFinished = false
    let first = Task {
      let result = await reader.read([1], until: .now.advanced(by: .milliseconds(100)))
      firstFinished = true
      return result
    }
    try await waitUntil { probe.calls == [[1]] }
    var pendingFinished = false
    let pending = Task {
      let result = await reader.read([2], until: .now.advanced(by: .milliseconds(100)))
      pendingFinished = true
      return result
    }
    try await waitUntil { firstFinished && pendingFinished }
    #expect(await first.value == nil)
    #expect(await pending.value == nil)
    #expect(probe.calls == [[1]])

    probe.release()
    try await waitUntil { probe.completedCalls == 1 }
    #expect(await first.value == nil, "The late physical result must remain unpublished.")
    let recovered = Task { await reader.read([3]) }
    try await waitUntil { probe.calls.count == 2 }
    #expect(probe.calls == [[1], [3]], "An expired pending read must never start later.")
    probe.release()
    #expect(await recovered.value?.map(\.id) == [3])
    #expect(probe.maximumConcurrent == 1)
  }

  @Test("Only the newest pending query runs and old results never publish")
  func coalescesPendingReads() async throws {
    let probe = BlockingWindowLoad()
    let reader = WindowMetadataReader(load: probe.load)
    defer { reader.shutdown(); probe.release(3) }
    var firstFinished = false
    let first = Task {
      defer { firstFinished = true }
      return await reader.read([1])
    }
    try await waitUntil { probe.calls == [[1]] }
    var middleFinished = false
    let middle = Task {
      let result = await reader.read([2])
      middleFinished = true
      return result
    }
    await Task.yield()
    let last = Task { await reader.read([3]) }
    try await waitUntil { firstFinished && middleFinished }
    #expect(await middle.value == nil)
    #expect(probe.calls == [[1]])
    probe.release()
    #expect(await first.value == nil)
    try await waitUntil { probe.calls.count == 2 }
    #expect(probe.calls == [[1], [3]])
    probe.release()
    #expect(await last.value?.map(\.id) == [3])
    #expect(probe.maximumConcurrent == 1)
    #expect(!probe.ranOnMain)
  }

  @Test("Cancellation completes promptly while the blocking call retains its serial slot")
  func cancellationDoesNotOverlapQueries() async throws {
    let probe = BlockingWindowLoad()
    let reader = WindowMetadataReader(load: probe.load)
    defer { reader.shutdown(); probe.release(3) }
    let first = Task { await reader.read([1]) }
    try await waitUntil { probe.calls.count == 1 }
    first.cancel()
    #expect(await first.value == nil)
    var pendingFinished = false
    let pending = Task {
      let value = await reader.read([2])
      pendingFinished = true
      return value
    }
    await Task.yield()
    pending.cancel()
    #expect(await pending.value == nil)
    #expect(pendingFinished)
    let final = Task { await reader.read([3]) }
    await Task.yield()
    #expect(probe.calls == [[1]])
    probe.release()
    try await waitUntil { probe.calls.count == 2 }
    #expect(probe.calls == [[1], [3]])
    probe.release()
    #expect(await final.value?.map(\.id) == [3])
    #expect(probe.maximumConcurrent == 1)
  }

  @Test("Shutdown releases active and pending waiters and refuses later reads")
  func shutdownCompletesEveryWaiter() async throws {
    let probe = BlockingWindowLoad()
    let reader = WindowMetadataReader(load: probe.load)
    defer { reader.shutdown(); probe.release(3) }
    let active = Task { await reader.read([1]) }
    try await waitUntil { probe.calls.count == 1 }
    let pending = Task { await reader.read([2]) }
    await Task.yield()
    reader.shutdown()
    #expect(await active.value == nil)
    #expect(await pending.value == nil)
    #expect(await reader.read([3]) == nil)
    probe.release()
    try await Task.sleep(for: .milliseconds(10))
    #expect(probe.calls == [[1]])
  }

  @Test("Invalidating reads allows a new request without reviving the old result")
  func invalidationRemainsReusable() async throws {
    let probe = BlockingWindowLoad()
    let reader = WindowMetadataReader(load: probe.load)
    defer { reader.shutdown(); probe.release(3) }
    let old = Task { await reader.read([1]) }
    try await waitUntil { probe.calls.count == 1 }
    reader.cancelAll()
    #expect(await old.value == nil)
    let current = Task { await reader.read([2]) }
    probe.release()
    try await waitUntil { probe.calls.count == 2 }
    probe.release()
    #expect(await current.value?.map(\.id) == [2])
  }
}

private final class BlockingWindowLoad: @unchecked Sendable {
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private var recordedCalls: [[UInt32]] = []
  private var concurrent = 0
  private var maximum = 0
  private var onMain = false

  var calls: [[UInt32]] { lock.withLock { recordedCalls } }
  var completedCalls: Int { lock.withLock { recordedCalls.count - concurrent } }
  var maximumConcurrent: Int { lock.withLock { maximum } }
  var ranOnMain: Bool { lock.withLock { onMain } }

  func load(_ ids: [UInt32]) -> [WindowMetadata] {
    lock.withLock {
      recordedCalls.append(ids)
      concurrent += 1
      maximum = max(maximum, concurrent)
      onMain = onMain || Thread.isMainThread
    }
    gate.wait()
    lock.withLock { concurrent -= 1 }
    return ids.map { WindowMetadata(id: $0, pid: 100, frame: CGRect(x: 0, y: 0, width: 24, height: 24), isVisible: true) }
  }

  func release(_ count: Int = 1) { for _ in 0..<count { gate.signal() } }
}

@Suite("Latest native inspection", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct LatestNativeInspectionTests {
  @Test("An offscreen drag anchor remains readable by its exact window ID")
  func offscreenDragAnchor() async throws {
    try StatusBarFixture.requireAppClosed()
    NSApplication.shared.setActivationPolicy(.accessory)
    let panel = NSPanel(contentRect: NSRect(x: -600, y: 0, width: 40, height: 37),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)))
    defer { panel.close() }
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    panel.orderOut(nil)
    try await Task.sleep(for: .milliseconds(100))
    let id = try #require(UInt32(exactly: panel.windowNumber))
    let all = NativeMenuBarController.readStatusWindows(owners: [ProcessInfo.processInfo.processIdentifier])
    let anchor = try #require(all.first { $0.binding.id == id })
    try #require(!anchor.isOnscreen)
    let targeted = NativeMenuBarController.readStatusWindows(id: id)
    #expect(targeted.count == 1)
    #expect(targeted.first?.binding == anchor.binding)
    #expect(targeted.first?.frame == anchor.frame)
    #expect(targeted.first?.isOnscreen == false)
  }

  @Test("Control or source visibility changes discard outdated inspections")
  func outdatedReadsNeverProduceInspection() async throws {
    try StatusBarFixture.requireAppClosed()
    let probe = BlockingWindowLoad()
    defer { probe.release(4) }
    let controls = StatusBarFixture(length: 24, metadataReader: WindowMetadataReader(load: probe.load))
    let launcher = controls.launcher
    let native = controls.native
    native.reveal(keepBoundaryVisible: true)
    defer { controls.close() }
    try await Task.sleep(for: .milliseconds(250))
    let unchanged = Task { await native.inspectLatest([]) }
    try await waitUntil { probe.calls.count == 1 }
    probe.release()
    _ = try await unchanged.value.get()

    let resized = Task { await native.inspectLatest([]) }
    try await waitUntil { probe.calls.count == 2 }
    let width = try #require(launcher.button?.bounds.width)
    launcher.length = 64
    try await waitUntil { launcher.button?.bounds.width != width }
    probe.release()
    #expect(await resized.value == .failure(.init(.environmentChanged)))

    let sourceID = UInt32.max
    let sources = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "100:fixture",
      processIdentifier: 100, bundleIdentifier: "example.fixture", applicationName: "Fixture",
      role: "AXMenuBarItem", frame: ItemFrame(x: -100, y: 0, width: 24, height: 24),
      actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0,
      isOnscreen: false, statusWindowIdentifier: sourceID)])
    let visibilityChanged = Task { await native.inspectLatest(sources) }
    try await waitUntil { probe.calls.count == 3 }
    #expect(probe.calls.last?.contains(sourceID) == true)
    probe.release()  // The fresh window metadata reports it visible.
    #expect(await visibilityChanged.value
      == .failure(.init(visibilityChange: .becameOnscreen, bundleIdentifier: "example.fixture")))

    let revealed = Task { await native.inspectLatest([]) }
    try await waitUntil { probe.calls.count == 4 }
    native.reveal()
    #expect(await revealed.value == .failure(.init(.environmentChanged)))
    probe.release()
    #expect(probe.maximumConcurrent == 1)
  }
}
