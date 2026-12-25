import CoreGraphics

public struct PointerEventSpecification: Equatable, Sendable {
  public let kind: CGEventType
  public let location: CGPoint
  public let commandOnly: Bool

  public init(_ kind: CGEventType, _ location: CGPoint, commandOnly: Bool = false) {
    self.kind = kind
    self.location = location
    self.commandOnly = commandOnly
  }
}

public struct SafeDefaultCorrectionPlan: Equatable, Sendable {
  public let identity: ProvisionalIdentityKey
  public let processIdentifier: Int32
  public let events: [PointerEventSpecification]
}

public enum SafeDefaultCorrectionDisposition: Equatable, Sendable {
  case noMoveRequired
  case move(SafeDefaultCorrectionPlan)
}

public enum SafeDefaultCorrectionPlanningError: String, Error, Sendable {
  case targetNotUnique
  case targetAmbiguous
  case targetProtected
  case targetGeometryUnavailable
  case targetOutsideBoundaryRow
  case boundaryGeometryUnavailable
  case launcherGeometryUnavailable
  case launcherNotOnSafeSide
  case unsafeMenuBarGeometry
}

public struct SafeDefaultCorrectionPlanner: Sendable {
  public static let defaultDragStepCount = 8

  private let dragStepCount: Int

  public init(dragStepCount: Int = defaultDragStepCount) {
    precondition(dragStepCount > 0)
    self.dragStepCount = dragStepCount
  }

  public func plan(target identity: ProvisionalIdentityKey, in items: [ClassifiedSourceItem],
    boundaryFrame boundary: ItemFrame, launcherFrame launcher: ItemFrame, safeMenuBarFrame safe: ItemFrame
  ) throws -> SafeDefaultCorrectionDisposition {
    typealias Failure = SafeDefaultCorrectionPlanningError
    guard boundary.isUsable else { throw Failure.boundaryGeometryUnavailable }
    guard launcher.isUsable else { throw Failure.launcherGeometryUnavailable }
    guard launcher.x >= boundary.maxX else { throw Failure.launcherNotOnSafeSide }
    guard safe.isUsable, safe.contains(boundary), safe.contains(launcher) else {
      throw Failure.unsafeMenuBarGeometry
    }
    var matches = items.lazy.filter { $0.identity.provisionalKey == identity }.makeIterator()
    guard let target = matches.next(), matches.next() == nil else { throw Failure.targetNotUnique }
    guard target.identity.status != .ambiguous else { throw Failure.targetAmbiguous }
    guard target.manageability.status != .protected else { throw Failure.targetProtected }
    guard let frame = target.observation.frame, frame.isUsable else { throw Failure.targetGeometryUnavailable }
    guard frame.y < boundary.maxY, frame.maxY > boundary.y,
      launcher.y < boundary.maxY, launcher.maxY > boundary.y, safe.contains(frame)
    else { throw Failure.targetOutsideBoundaryRow }
    guard frame.midX < boundary.maxX else { return .noMoveRequired }

    let source = CGPoint(x: frame.midX, y: frame.midY)
    let destination = CGPoint(x: launcher.minX + 1, y: launcher.midY)
    var events: [PointerEventSpecification] = []
    events.reserveCapacity(dragStepCount + 3)
    events.append(.init(.mouseMoved, source))
    events.append(.init(.leftMouseDown, source, commandOnly: true))
    for step in 1...dragStepCount {
      let progress = Double(step) / Double(dragStepCount)
      let point = CGPoint(x: source.x + (destination.x - source.x) * progress,
        y: source.y + (destination.y - source.y) * progress)
      events.append(.init(.leftMouseDragged, point, commandOnly: true))
    }
    events.append(.init(.leftMouseUp, destination, commandOnly: true))
    return .move(.init(identity: identity, processIdentifier: target.observation.processIdentifier, events: events))
  }
}

extension ItemFrame {
  public var minX: Double { x }
  public var maxX: Double { x + width }
  public var maxY: Double { y + height }
  public var midX: Double { x + (width / 2) }
  public var midY: Double { y + (height / 2) }

  public func contains(_ other: ItemFrame) -> Bool {
    other.minX >= minX
      && other.maxX <= maxX
      && other.y >= y
      && other.maxY <= maxY
  }
}
