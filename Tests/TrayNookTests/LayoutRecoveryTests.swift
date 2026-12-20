import Foundation
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Deferred layout work")
@MainActor
struct LayoutRecoveryTests {
  private func fixture(window: UInt32? = 11) -> ClassifiedSourceItem {
    IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "100:fixture", processIdentifier: 100,
      bundleIdentifier: "example.fixture", applicationName: "Fixture", role: "AXMenuBarItem",
      frame: ItemFrame(x: 1250, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: true,
      statusWindowIdentifier: window)])[0]
  }

  @Test("Interruptions yield immediately and exhaust a per-item budget, even in a batch")
  func boundedBacklog() throws {
    let source = fixture()
    var queue = PlacementBacklog()
    for previous in 0..<3 {
      queue.deferMove("first", source: source, to: .dropdown, priorInterruptions: previous)
      queue.deferMove("next", source: source, to: .menuBar, priorInterruptions: 0)
      #expect(queue.isWaiting == (previous < 2))
      #expect(queue.requests["first"]?.interruptions == previous + 1)
    }
    #expect(queue.paused)
    queue.togglePause()
    #expect(queue.isWaiting && queue.requests["first"]?.interruptions == 0)
    queue.togglePause()
    #expect(!queue.isWaiting)
    queue.hold("next", source: source, to: .alwaysHidden)
    #expect(queue.paused && queue.requests["next"]?.destination == .alwaysHidden)
    queue.remove("first")
    #expect(queue.paused)
    queue.remove("next")
    #expect(!queue.paused && !queue.isWaiting)
  }

  @Test("An old placement cannot be replayed after Undo, owner exit or a window replacement")
  func revalidatesPendingMove() throws {
    var queue = PlacementBacklog()
    queue.deferMove("item", source: fixture(), to: .dropdown, priorInterruptions: 0)
    let request = try #require(queue.requests["item"])
    #expect(request.matches(fixture(), destination: .dropdown))
    #expect(!request.matches(fixture(), destination: .menuBar))
    #expect(!request.matches(fixture(window: 12), destination: .dropdown))
    #expect(!request.matches(nil, destination: .dropdown))
  }

  @Test("Missing or null window IDs cannot confirm the source of a deferred drag",
    arguments: [UInt32?.none, 0])
  func unverifiedDeferredSource(window: UInt32?) throws {
    var queue = PlacementBacklog()
    queue.deferMove("example.fixture", source: fixture(window: window), to: .dropdown, priorInterruptions: 0)
    let request = try #require(queue.requests["example.fixture"])
    #expect(!request.matches(fixture(window: window), destination: .dropdown))
  }

  @Test("Only a current Control Center visibility transition gets a second targeted read")
  func controlCenterRecheck() async {
    let control = "com.apple.controlcenter"
    for (owner, current, expected) in [(control, true, 2), (control, false, 1), ("example.app", true, 1)] {
      var reads = 0
      let failure = DiagnosticHistory.NativeInspectionFailure(visibilityChange: .becameOffscreen,
        bundleIdentifier: owner)
      let result = await InventoryService.inspect(isCurrent: { current }, read: {
        reads += 1
        return reads == 1 ? .failure(failure) : .success(.init(setupMessage: nil, items: [:]))
      })
      #expect(reads == expected)
      if expected == 2 { #expect((try? result.get()) != nil) }
      else { #expect(result == .failure(failure)) }
    }
  }

  @Test("A second refusal remains unsafe and cannot start another retry")
  func persistentMismatch() async {
    var reads = 0
    let failure = DiagnosticHistory.NativeInspectionFailure(visibilityChange: .becameOffscreen,
      bundleIdentifier: "com.apple.controlcenter")
    let result = await InventoryService.inspect(isCurrent: { true }, read: {
      reads += 1
      return .failure(failure)
    })
    #expect(reads == 2 && result == .failure(failure))
  }

  @Test("Display bursts coalesce and cancelled recovery cannot refresh")
  func debounce() async throws {
    let scheduler = RecoveryScheduler()
    var refreshes = [Int]()
    for index in 0..<56 {
      scheduler.schedule(after: .milliseconds(5), ready: { true }, refresh: { refreshes.append(index) })
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while refreshes.isEmpty, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(refreshes == [55])
    scheduler.schedule(after: .zero, ready: { false }, refresh: { refreshes.append(56) })
    await Task.yield()
    scheduler.cancel()
    try await Task.sleep(for: .milliseconds(20))
    #expect(refreshes == [55])
  }

  @Test("A stuck discovery releases its caller and ignores the late result")
  func discoveryTimeout() async throws {
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let reader = LatestRead<Int, Int>(label: "test.discovery", timeout: .seconds(2)) { input in
      if input == 0 { gate.wait() }
      return input
    }
    let result = await reader.read(0, until: .now.advanced(by: .milliseconds(50)))
    #expect(result == nil)
    gate.signal()
    #expect(await reader.read(1) == 1)
    reader.shutdown()
  }
}
