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

extension PointerEventSpecification {
  /// An empty sequence means the source is already on the visible side.
  public static func dragToMenuBar(target identity: ProvisionalIdentityKey, in items: [ClassifiedSourceItem],
    boundaryFrame boundary: ItemFrame, launcherFrame launcher: ItemFrame, safeMenuBarFrame safe: ItemFrame,
    dragStepCount: Int = 8) throws -> [Self] {
    precondition(dragStepCount > 0)
    typealias Failure = SafeDefaultCorrectionPlanningError
    guard boundary.isUsable else { throw Failure.boundaryGeometryUnavailable }
    guard launcher.isUsable else { throw Failure.launcherGeometryUnavailable }
    guard launcher.x >= boundary.maxX else { throw Failure.launcherNotOnSafeSide }
    guard safe.isUsable, safe.contains(boundary), safe.contains(launcher) else {
      throw Failure.unsafeMenuBarGeometry
    }
    guard let target = items.only(where: { $0.identity.provisionalKey == identity }) else {
      throw Failure.targetNotUnique
    }
    guard target.identity.status != .ambiguous else { throw Failure.targetAmbiguous }
    guard target.manageability != .protected else { throw Failure.targetProtected }
    guard let frame = target.observation.frame, frame.isUsable else { throw Failure.targetGeometryUnavailable }
    guard frame.y < boundary.maxY, frame.maxY > boundary.y,
      launcher.y < boundary.maxY, launcher.maxY > boundary.y, safe.contains(frame)
    else { throw Failure.targetOutsideBoundaryRow }
    guard frame.midX < boundary.maxX else { return [] }

    let source = frame.center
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
    return events
  }
}
