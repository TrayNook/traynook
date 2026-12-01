import Testing

@testable import TrayNook

@Suite("Targeted menu-bar event delivery")
@MainActor
struct TargetedMenuBarEventRelayTests {
  @Test("Delivery in the last wait interval succeeds without extending the wait")
  func finalIntervalDelivery() async throws {
    var intervals = 0
    let delivered = try await TargetedMenuBarEventRelay.waitForDelivery(
      delivered: { intervals == 25 }, cancelled: { false }, postingRejected: { false },
      sleep: { intervals += 1 })
    #expect(delivered)
    #expect(intervals == 25)
  }

  @Test("Rejection in the last wait interval reports interrupted input")
  func finalIntervalRejection() async {
    var intervals = 0
    await #expect(throws: NativeMenuActionError.inputInterrupted) {
      _ = try await TargetedMenuBarEventRelay.waitForDelivery(
        delivered: { false }, cancelled: { false }, postingRejected: { intervals == 25 },
        sleep: { intervals += 1 })
    }
    #expect(intervals == 25)
  }

  @Test("Cancellation in the last wait interval remains cancellation")
  func finalIntervalCancellation() async {
    var intervals = 0
    await #expect(throws: CancellationError.self) {
      _ = try await TargetedMenuBarEventRelay.waitForDelivery(
        delivered: { false }, cancelled: { intervals == 25 }, postingRejected: { false },
        sleep: { intervals += 1 })
    }
    #expect(intervals == 25)
  }

  @Test("An event with no relay response still times out")
  func missingDelivery() async throws {
    var intervals = 0
    let delivered = try await TargetedMenuBarEventRelay.waitForDelivery(
      delivered: { false }, cancelled: { false }, postingRejected: { false },
      sleep: { intervals += 1 })
    #expect(!delivered)
    #expect(intervals == 25)
  }
}
