import CoreGraphics
import Testing

@testable import TrayNook

@Suite("Targeted menu-bar event delivery")
@MainActor
struct TargetedMenuBarEventRelayTests {
  @Test("An offscreen drag can land on a different display from the active menu bar")
  func nearestPointerEdge() {
    let active = CGRect(x: 1728, y: -356, width: 1920, height: 1080)
    let home = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    for displays in [[active, home], [home, active]] {
      func position(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
        NativeMenuBarController.targetedPointerPosition(at: CGPoint(x: x, y: y), displays: displays)
      }
      #expect(position(776, -344) == CGPoint(x: 776, y: 0))
      #expect(position(1700, -344) == CGPoint(x: 1728, y: -344))
      #expect(position(3100, -344) == CGPoint(x: 3100, y: -344))
      #expect(position(-1200, 18) == CGPoint(x: 0, y: 18))
      #expect(position(1628, -100) == nil)
    }
    #expect(NativeMenuBarController.targetedPointerPosition(at: .zero, displays: []) == nil)
    #expect(NativeMenuBarController.targetedPointerPosition(at: .zero, displays: [home, .zero]) == nil)
    #expect(NativeMenuBarController.targetedPointerPosition(at: CGPoint(x: -70, y: 10),
      displays: [home, CGRect(x: -1440, y: 0, width: 1440, height: 900)]) == CGPoint(x: -70, y: 10))
  }

  @Test("The return waits for a pause after menu dismissal and continued physical movement",
    arguments: [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
      .scrollWheel, .leftMouseUp, .rightMouseUp, .otherMouseUp])
  func quietBeforeReturn(_ event: CGEventType) {
    #expect(!NativeMenuBarController.returnPointerIsQuiet { $0 == event ? 0.3 : 1 })
    #expect(NativeMenuBarController.returnPointerIsQuiet { $0 == event ? 0.5 : 1 })
  }

  @Test("Movement after a return event continues from the user's pointer during the relay wait",
    arguments: [CGPoint(x: 1320, y: 18), CGPoint(x: -700, y: -1680)])
  func motionDuringReturn(_ target: CGPoint) async throws {
    let origin = CGPoint(x: 740, y: 490)
    var pointer = origin
    var received = false
    try await NativeMenuBarController.withTargetedPointer(from: origin, to: target,
      position: { pointer }, idle: { true }, warp: { pointer = $0; return .success }) { posting, delivered in
      try #require(posting())
      let success = try await TargetedMenuBarEventRelay.waitForDelivery(
        delivered: { received }, cancelled: { false }, postingRejected: { false }, sleep: {
          pointer = target
          received = true
          delivered()
          // The next physical mouse delta arrives before the relay's sleep ends.
          pointer.x += 12
          pointer.y += 8
        })
      #expect(success)
    }
    #expect(pointer == CGPoint(x: origin.x + 12, y: origin.y + 8))
  }

  @Test("Cleanup never reclaims a newer pointer that later crosses the drop point")
  func userPositionWins() async throws {
    let origin = CGPoint(x: 750, y: 450)
    let target = CGPoint(x: 1330, y: 18)
    var pointer = origin
    try await NativeMenuBarController.withTargetedPointer(from: origin, to: target,
      position: { pointer }, idle: { true }, warp: { _ in
        Issue.record("The user already moved the pointer")
        return .success
      }) { posting, delivered in
      try #require(posting())
      pointer = CGPoint(x: 1310, y: 50)
      delivered()
      pointer = target
    }
  }

  @Test("A rejected post never owns the cursor, even at the exact menu-bar destination")
  func rejectedPostLeavesPointerAlone() async throws {
    let target = CGPoint(x: 1330, y: 18)
    try await NativeMenuBarController.withTargetedPointer(from: .zero, to: target,
      position: { target }, idle: { true }, warp: { _ in
        Issue.record("No event was posted")
        return .success
      }) { posting, _ in
      #expect(!posting())
    }
  }

  @Test("A delayed WindowServer position is restored once, and only while input remains idle",
    arguments: [false, true])
  func delayedPosition(interrupted: Bool) async throws {
    let origin = CGPoint(x: 750, y: 450)
    let target = CGPoint(x: 1330, y: 18)
    var pointer = origin
    var idle = true
    var warps = 0
    try await NativeMenuBarController.withTargetedPointer(from: origin, to: target,
      position: { pointer }, idle: { idle }, warp: { pointer = $0; warps += 1; return .success }) { posting, delivered in
      try #require(posting())
      delivered()
      #expect(warps == 0)
      pointer = target
      idle = !interrupted
    }
    #expect(warps == (interrupted ? 0 : 1))
    #expect(pointer == (interrupted ? target : origin))
  }

  @Test("An interrupted relay restores only its own outstanding displacement", arguments: [false, true])
  func interruptedRelay(userMoved: Bool) async {
    let origin = CGPoint(x: 740, y: 490)
    let target = CGPoint(x: 1320, y: 18)
    let user = CGPoint(x: 502, y: 330)
    var pointer = origin
    await #expect(throws: CancellationError.self) {
      try await NativeMenuBarController.withTargetedPointer(from: origin, to: target,
        position: { pointer }, idle: { true }, warp: { pointer = $0; return .success }) { posting, _ in
        try #require(posting())
        pointer = userMoved ? user : target
        throw CancellationError()
      }
    }
    #expect(pointer == (userMoved ? user : origin))
  }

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
