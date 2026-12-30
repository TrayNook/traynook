import CoreGraphics
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Targeted menu-bar event delivery")
@MainActor
struct TargetedMenuBarEventRelayTests {
  @Test("Visible reorder holds its slot without accepting a newly exposed neighbouring window")
  func crowdedReorderHold() {
    typealias Controller = NativeMenuBarController
    typealias Window = Controller.StatusWindow
    let row = ItemFrame(x: 1000, y: -1, width: 700, height: 39)
    func window(_ id: UInt32, x: Double, visible: Bool = true) -> Window {
      (.init(id: id, pid: 12, bundle: "example.fixture"),
        ItemFrame(x: x, y: 0, width: 36, height: 37), visible)
    }
    let clipped = window(1, x: 976, visible: false)
    let source = window(2, x: 1400)
    let anchor = window(3, x: 1472)
    let before = [clipped, source, anchor]
    let origin = CGPoint(x: 610, y: 980)
    let hold = Controller.placementHoldPoint(origin, source: source.frame, row: row)
    #expect(hold == CGPoint(x: 1418, y: 18))
    func canDrop(_ live: [Window]) -> Bool {
      Controller.dragRowMatches(before, live: live, row: row,
        source: source.binding, pressing: false, anchor: anchor.binding, frame: anchor.frame)
    }
    #expect(canDrop(before))
    #expect(!canDrop([window(1, x: clipped.frame.x + source.frame.width), source, anchor]))
  }

  @Test("A queued drag follows a sliding neighbour only at its fresh edge and in its original slot",
    arguments: [false, true])
  func dragAnchorDuringHold(hidden: Bool) {
    typealias Window = NativeMenuBarController.StatusWindow
    let row = ItemFrame(x: 0, y: -1, width: 1600, height: 26)
    func window(_ id: UInt32, x: Double, y: Double = 0, pid: Int32 = 12) -> Window {
      (.init(id: id, pid: pid, bundle: "example.\(pid)"),
        ItemFrame(x: x, y: y, width: 24, height: 24), x >= 0)
    }
    let x = hidden ? -720.0 : 1250.0
    let source = window(1, x: 1130)
    let anchor = window(2, x: x)
    let next = window(3, x: x + 60)
    let before = [source, anchor, next]
    let shifted = window(2, x: x + 20)
    func accepts(_ live: [Window], at target: Window, pressing: Bool = false) -> Bool {
      NativeMenuBarController.dragRowMatches(before, live: live, row: row,
        source: source.binding, pressing: pressing, anchor: anchor.binding, frame: target.frame)
    }
    #expect(accepts(before.reversed(), at: anchor, pressing: true))
    let lifted = [next, shifted, window(1, x: x + 100)]
    #expect(!accepts(lifted, at: shifted, pressing: true))
    #expect(accepts(lifted, at: shifted))
    #expect(!accepts(lifted, at: anchor))
    #expect(!accepts([source, next], at: anchor))
    #expect(!accepts(before + [anchor], at: anchor))
    #expect(!accepts([source, window(2, x: x, pid: 82), next], at: anchor))
    #expect(!accepts([window(1, x: 1130, pid: 82), anchor, next], at: anchor))
    #expect(!accepts([source, anchor, window(3, x: x - 40)], at: anchor))
    #expect(!accepts(before + [window(4, x: x - 30)], at: anchor))
    #expect(accepts(before + [window(4, x: x - 30, y: -900)], at: anchor))
    let crossed = window(2, x: hidden ? 1250 : -720)
    #expect(!accepts([source, crossed, next], at: crossed))
  }

  @Test("Interrupted drags release a lost session up once and leave a physical press alone")
  func interruptedDragRelease() {
    let needsRelease = NativeMenuBarController.needsSessionRelease
    // Cancelled during dwell, before any up could have reached the session.
    #expect(needsRelease(false, true, false))
    // The tap missed its callback. Distinguish a lost up from one already applied.
    #expect(needsRelease(true, true, false))
    #expect(!needsRelease(true, false, false))
    #expect(!needsRelease(true, true, true))
    #expect(!needsRelease(false, true, true))
  }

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

  @Test("An offscreen drag can clamp to its own row below a wider display",
    arguments: ["nearest", "row", "interrupted", "elsewhere", "aligned", "changed"])
  func stackedDisplayClamp(_ scenario: String) async throws {
    typealias Controller = NativeMenuBarController
    let active = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let home = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let above = CGRect(x: -700, y: -1692, width: 3008, height: 1692)
    let displays = [home, above]
    let event = CGPoint(x: -1856, y: 18.5)
    let nearest = try #require(Controller.targetedPointerPosition(at: event, displays: displays))
    #expect(nearest == CGPoint(x: -700, y: -1))
    var screens = displays
    if scenario == "aligned" { screens.append(CGRect(x: 1728, y: 0, width: 1600, height: 900)) }
    if scenario == "changed" { screens[0] = home.offsetBy(dx: 100, dy: 0) }
    let edge = Controller.targetedRowEdge(at: event, on: active, displays: screens)
    let ambiguous = ["aligned", "changed"].contains(scenario)
    #expect(edge == (ambiguous ? nil : CGPoint(x: 0, y: 18.5)))
    #expect(Controller.targetedRowEdge(at: CGPoint(x: 500, y: 18), on: active, displays: screens) == nil)

    let origin = CGPoint(x: 1320, y: 156)
    let landing = scenario == "nearest" ? nearest : CGPoint(x: 0, y: scenario == "elsewhere" ? 64 : 18)
    var pointer = origin
    var idle = true
    try await Controller.withTargetedPointer(from: origin, to: nearest, rowEdge: edge,
      position: { pointer }, idle: { idle }, warp: { pointer = $0; return .success }) { posting, delivered in
      try #require(posting())
      pointer = landing
      idle = scenario != "interrupted"
      delivered()
    }
    #expect(pointer == (["nearest", "row"].contains(scenario) ? origin : landing))
  }

  @Test("Compact drags keep the separator or visible source on its verified row",
    arguments: [18.0, 40.0, 52.0])
  func compactPlacement(width: Double) {
    typealias Controller = NativeMenuBarController
    let origin = CGPoint(x: 1376, y: 785)
    let row = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    func hold(x: Double, y: Double = 0) -> CGPoint {
      let source = ItemFrame(x: x, y: y, width: width, height: 37)
      return Controller.placementHoldPoint(origin, source: source, row: row)
    }
    #expect(hold(x: 1049) == CGPoint(x: 1049 + width / 2, y: 18))
    #expect(hold(x: 950) == origin)
    #expect(hold(x: 1049, y: -1692) == origin)
    #expect(hold(x: -600) == origin)
  }

  @Test("A promoted icon stays in its visible slot while the return anchor is revalidated",
    arguments: [CGPoint(x: 1376, y: 786), CGPoint(x: 0, y: 18)])
  func visibleReturnHold(origin: CGPoint) {
    let display = ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let row = ItemFrame(x: 956, y: -1, width: 772, height: 39)
    let source = ItemFrame(x: 1467, y: 0, width: 52, height: 37)
    let point = NativeMenuBarController.placementHoldPoint(origin, source: source, row: row,
      returningOn: display)
    #expect(point == CGPoint(x: 1493, y: 18))
  }

  @Test("An idle pointer at the left edge stays clear of the divider during a clipped return",
    arguments: [false, true])
  func returnAtDisplayEdge(external: Bool) {
    typealias Controller = NativeMenuBarController
    let display = external ? ItemFrame(x: -700, y: -1692, width: 3008, height: 1692)
      : ItemFrame(x: 0, y: 0, width: 1728, height: 1117)
    let row = ItemFrame(x: display.x + 940, y: display.y - 1, width: 760, height: external ? 26 : 39)
    let origin = CGPoint(x: display.x, y: display.y + 18)
    let clipped = ItemFrame(x: row.x - 20, y: display.y, width: 38, height: row.height - 2)
    let point = Controller.placementHoldPoint(origin, source: clipped, row: row, returningOn: display)
    #expect(point.y > row.maxY && point.y < display.maxY)
    #expect(point.x > display.x && point.x < display.maxX)
    for ordinary in [CGPoint(x: origin.x + 80, y: origin.y), CGPoint(x: origin.x, y: origin.y + 100),
      CGPoint(x: origin.x - 1, y: origin.y)] {
      #expect(Controller.placementHoldPoint(ordinary, source: clipped, row: row, returningOn: display) == ordinary)
    }

    var cursor = origin
    var idle = true
    func move(_ from: CGPoint, _ to: CGPoint) -> Bool {
      Controller.moveIdlePointer(from: from, to: to, position: { cursor }, idle: { idle },
        warp: { cursor = $0; return .success })
    }
    #expect(move(origin, point))
    #expect(move(point, origin))
    #expect(cursor == origin)
    #expect(move(origin, point))
    idle = false
    #expect(!move(point, origin))
    idle = true
    cursor.x += 1
    #expect(!move(point, origin))
    #expect(cursor.x == point.x + 1)
  }

  @Test("The return waits for a pause after menu dismissal and continued physical movement",
    arguments: [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
      .scrollWheel, .leftMouseUp, .rightMouseUp, .otherMouseUp])
  func quietBeforeReturn(_ event: CGEventType) {
    #expect(!NativeMenuBarController.returnInputIsQuiet { $0 == event ? 0.3 : 1 })
    #expect(NativeMenuBarController.returnInputIsQuiet { $0 == event ? 0.5 : 1 })
  }

  @Test("An automatic return waits for both key press and release to settle",
    arguments: [CGEventType.keyDown, .keyUp])
  func quietAfterTyping(_ event: CGEventType) {
    #expect(!NativeMenuBarController.returnInputIsQuiet { $0 == event ? 0.9 : 2 })
    #expect(NativeMenuBarController.returnInputIsQuiet { $0 == event ? 1 : 2 })
    #expect(NativeMenuBarController.returnInputIsQuiet(automatically: false) { $0 == event ? 0.9 : 2 })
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
