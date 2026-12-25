import AppKit
import ApplicationServices
import Foundation

public enum AccessibilityInventoryTuning {
  /// Public Accessibility messaging is synchronous. A bounded timeout prevents
  /// one unresponsive process from stalling the complete inventory loop.
  public static let defaultMessagingTimeoutSeconds = 0.2
  public static let minimumMessagingTimeoutSeconds = 0.01
  public static let maximumMessagingTimeoutSeconds = 2.0
  public static let defaultScanBudgetSeconds = 2.0
  public static let allowedScanBudgetSeconds = 0.01...10.0
  public static let maximumDescendantCount = 512
  public static let maximumDiagnosticFailures = 16
}

func accessibilityErrorRequiresIncompleteSnapshot(
  _ error: AXError,
  for operation: AccessibilityScanOperation
) -> Bool {
  if operation == .timeoutConfiguration {
    return error != .success
  }

  switch error {
  case .success, .attributeUnsupported, .actionUnsupported,
    .notificationUnsupported, .notImplemented, .noValue,
    .parameterizedAttributeUnsupported:
    return false
  default:
    return true
  }
}

func accessibilityTraversalCanAppend(
  currentCount: Int,
  additionalCount: Int
) -> Bool {
  guard currentCount >= 0, additionalCount >= 0 else {
    return false
  }
  return additionalCount
    <= AccessibilityInventoryTuning.maximumDescendantCount - currentCount
}

public func accessibilityTraversalVisitsChildren(role: String?) -> Bool {
  role != (kAXMenuBarItemRole as String)
}

struct StatusWindowInventory {
  let windows: [StatusWindowState]
  let sources: [StatusWindowState]

  static func read() -> Self? {
    guard let metadata = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else { return nil }
    return Self(metadata: metadata, displays: activeDisplayFrames())
  }

  init?(metadata: [[String: Any]], displays: [CGRect]) {
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
    var ownFrames: [CGRect] = []
    var windows: [StatusWindowState] = []
    for window in metadata {
      guard let layer = window[kCGWindowLayer as String] as? Int else { return nil }
      guard layer == statusLevel else { continue }
      guard let rawOwner = window[kCGWindowOwnerPID as String] as? Int,
        let owner = Int32(exactly: rawOwner), owner > 0 else { return nil }
      let rect = (window[kCGWindowBounds as String] as? [String: Any]).flatMap {
        CGRect(dictionaryRepresentation: $0 as CFDictionary)
      }
      // Our controls measure row height but never become inventory sources.
      if owner == ownPID {
        if let rect, ItemFrame(rect).isUsable { ownFrames.append(rect) }
        continue
      }
      guard let rawID = window[kCGWindowNumber as String] as? Int,
        let id = UInt32(exactly: rawID), id > 0, let rect,
        rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width.isFinite, rect.size.height.isFinite,
        rect.size.width >= 0, rect.size.height >= 0, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
      // CGWindow.h defines an absent visibility key as offscreen. A present
      // value must be a Boolean, including for empty offscreen placeholders.
      var visible = false
      if let value = window[kCGWindowIsOnscreen as String] {
        guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let flag = value as? Bool else { return nil }
        visible = flag
      }
      if !visible, rect.isEmpty { continue }
      let frame = ItemFrame(rect)
      guard frame.isUsable else { return nil }
      windows.append(.init(processIdentifier: owner, windowIdentifier: id, frame: frame, isOnscreen: visible))
    }
    self.windows = windows
    sources = statusWindowSourceCandidates(in: windows, ownFrames: ownFrames, displays: displays)
  }

  var concealmentStates: [StatusWindowState] {
    sources.sorted { $0.windowIdentifier < $1.windowIdentifier }
  }
}

private func statusWindowSourceCandidates(in windows: [StatusWindowState],
  ownFrames: [CGRect], displays: [CGRect]) -> [StatusWindowState] {
  let geometry = displays.filter { ItemFrame($0).isUsable }.map { display in
    // An expanded boundary can stretch onto another display. Its right edge
    // stays on the menu bar whose thickness it measures.
    let height = ownFrames.filter {
      $0.minY == display.minY && $0.maxX > display.minX && $0.maxX <= display.maxX
        && $0.height < display.height
    }.map(\.height).min()
    return (display: display, rowHeight: height)
  }
  return windows.compactMap { window in
    let frame = window.frame
    guard frame.isUsable else { return window }
    let bounds = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
    let matching = geometry.filter { $0.display.intersects(bounds) }
    // Concealed windows can lie outside all displays; unknown rows remain possible sources.
    guard !matching.isEmpty, matching.allSatisfy({ $0.rowHeight != nil }) else { return window }
    // A concealed item can slide left onto a neighboring desktop below its menu bar.
    // Keep an exact row match as a candidate without assigning it a visible row.
    if !window.isOnscreen, geometry.contains(where: {
      bounds.maxX <= $0.display.minX && bounds.minY == $0.display.minY && bounds.height == $0.rowHeight
    }) { return window }
    guard matching.contains(where: { geometry in
      guard let height = geometry.rowHeight else { return true }
      return frame.height <= 2 * height
        && frame.y < geometry.display.minY + height && frame.maxY > geometry.display.minY
    }) else { return nil }
    guard matching.count == 1, let match = matching.first, let height = match.rowHeight,
      window.isOnscreen, match.display.contains(bounds),
      frame.y == match.display.minY, frame.height == height else { return window }
    var bound = window
    bound.menuBarRow = ItemFrame(x: match.display.minX, y: match.display.minY,
      width: match.display.width, height: height)
    return bound
  }
}

private func activeDisplayFrames() -> [CGRect] {
  var count: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
  var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
  guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
  return displays.prefix(Int(count)).compactMap { DisplayGeometry.bounds(of: $0) }
}

private func statusWindow(_ window: StatusWindowState, overlaps item: RawSourceItemObservation) -> Bool {
  guard item.processIdentifier == window.processIdentifier,
    let frame = item.frame, frame.isUsable, window.frame.isUsable,
    // Apps also open panels at the status level (DockDoor's preview spans the
    // display). Only a menu-bar-row-sized window can be the item's own.
    window.frame.height <= 2 * frame.height else { return false }
  return frame.x < window.frame.maxX && frame.maxX > window.frame.x
    && frame.y < window.frame.maxY && frame.maxY > window.frame.y
}

/// Visibility can be known even when a window ID is ambiguous. A unique
/// visible match takes precedence over any stale offscreen copies.
func statusWindowMatch(of item: RawSourceItemObservation, in windows: [StatusWindowState])
  -> (isOnscreen: Bool?, id: UInt32?) {
  var visible: Bool?
  var id: UInt32?
  for window in windows where statusWindow(window, overlaps: item) {
    if window.isOnscreen {
      if visible == true { return (true, nil) }
      visible = true
      id = window.windowIdentifier
    } else if visible != true {
      id = visible == nil ? window.windowIdentifier : nil
      visible = false
    }
  }
  return (visible, id)
}

func unrepresentedStatusWindows(
  _ windows: [StatusWindowState], comparedTo items: [RawSourceItemObservation]
) -> [StatusWindowState] {
  let rows = items.compactMap(\.frame).filter(\.isUsable)
  // Side-by-side displays can share a Y coordinate. Use visible AX bindings
  // to distinguish their menu bars, retaining unknown or conflicting rows.
  let boundRows = windows.compactMap { window -> ItemFrame? in
    guard let row = window.menuBarRow, items.contains(where: { statusWindow(window, overlaps: $0) })
    else { return nil }
    return row
  }
  let activeRow = boundRows.first.flatMap { first in boundRows.allSatisfy { $0 == first } ? first : nil }
  // A clipped primary has no measured row of its own. At this point raw AX
  // observations don't yet carry window IDs, so establish the binding here.
  func mirrorsClippedPrimary(_ mirror: StatusWindowState, on activeRow: ItemFrame) -> Bool {
    let owner = mirror.processIdentifier
    let sources = items.filter { $0.processIdentifier == owner }
    let owned = windows.filter { $0.processIdentifier == owner }
    guard sources.count == 1, let source = sources.first, source.role == "AXMenuBarItem",
      let id = statusWindowMatch(of: source, in: owned).id,
      source.statusWindowIdentifier.map({ $0 == id }) ?? true,
      let primary = owned.first(where: { $0.windowIdentifier == id }),
      !primary.isOnscreen, activeRow.contains(primary.frame),
      primary.frame.y == activeRow.y, primary.frame.height == activeRow.height,
      Set(owned.map(\.windowIdentifier)).count == owned.count else { return false }
    return owned.allSatisfy { window in
      if window.windowIdentifier == id { return true }
      guard let row = window.menuBarRow, row != activeRow else { return false }
      return window.isOnscreen && row.contains(window.frame) && window.frame.width == primary.frame.width
        && owned.filter { $0.menuBarRow == row }.count == 1
    }
  }
  return windows.filter { window in
    if let activeRow, let row = window.menuBarRow, row != activeRow,
      windows.contains(where: { $0.menuBarRow == activeRow && $0.processIdentifier == window.processIdentifier
        && $0.frame.width == window.frame.width }) || mirrorsClippedPrimary(window, on: activeRow) { return false }
    return window.isOnscreen && !items.contains { statusWindow(window, overlaps: $0) }
      // Every status item owns one window per display. Windows on another
      // display's menu bar share no row with any AX item and are duplicates;
      // status-level panels taller than the row are not items either.
      && (rows.isEmpty || rows.contains {
        $0.y < window.frame.maxY && $0.maxY > window.frame.y && window.frame.height <= 2 * $0.height
      })
  }.map { window in
    // Status-window bounds include vertical padding outside the AX menu row.
    // Retain horizontal extent; unknown rows keep their full protected frame.
    let row = rows.first {
      $0.y < window.frame.maxY && $0.maxY > window.frame.y
    }
    let y = max(window.frame.y, row?.y ?? window.frame.y)
    let maxY = min(window.frame.maxY, row?.maxY ?? window.frame.maxY)
    return StatusWindowState(processIdentifier: window.processIdentifier,
      windowIdentifier: window.windowIdentifier,
      frame: ItemFrame(x: window.frame.x, y: y, width: window.frame.width, height: maxY - y),
      isOnscreen: true)
  }
}

final class AccessibilityScanIssueTracker {
  private let deadline: UInt64
  private let uptimeNanoseconds: () -> UInt64
  private var currentProcessIdentifier: Int32?
  private var currentBundleIdentifier: String?
  private var applicationStartedAt: UInt64 = 0
  private(set) var incompleteProcessIdentifiers = Set<Int32>()
  private var cannotCompleteProcessIdentifiers = Set<Int32>()

  private(set) var maximumApplicationScanMilliseconds = 0.0
  private(set) var firstFailures: [AccessibilityScanFailure] = []

  init(
    deadline: UInt64 = .max,
    uptimeNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
  ) {
    self.deadline = deadline
    self.uptimeNanoseconds = uptimeNanoseconds
  }

  var scanBudgetExceeded: Bool { uptimeNanoseconds() >= deadline }

  var snapshotIsComplete: Bool { !scanBudgetExceeded && incompleteApplicationCount == 0 }

  var incompleteApplicationCount: Int { incompleteProcessIdentifiers.count }
  var cannotCompleteApplicationCount: Int { cannotCompleteProcessIdentifiers.count }

  var currentApplicationIsComplete: Bool {
    guard !scanBudgetExceeded else {
      markCurrentApplicationIncomplete(operation: .budget)
      return false
    }
    guard let currentProcessIdentifier else { return false }
    return !incompleteProcessIdentifiers.contains(currentProcessIdentifier)
  }

  func beginApplication(_ processIdentifier: Int32, bundleIdentifier: String? = nil) {
    currentProcessIdentifier = processIdentifier
    currentBundleIdentifier = bundleIdentifier
    applicationStartedAt = uptimeNanoseconds()
  }

  func finishApplication(durationMilliseconds: Double) {
    maximumApplicationScanMilliseconds = max(maximumApplicationScanMilliseconds, durationMilliseconds)
    currentProcessIdentifier = nil
  }

  func record(_ error: AXError, operation: AccessibilityScanOperation = .message) {
    guard accessibilityErrorRequiresIncompleteSnapshot(error, for: operation) else { return }
    markCurrentApplicationIncomplete(operation: operation, error: error)
  }

  func markCurrentApplicationIncomplete(operation: AccessibilityScanOperation = .validation, error: AXError? = nil) {
    guard let processIdentifier = currentProcessIdentifier else { return }
    if error == .cannotComplete { cannotCompleteProcessIdentifiers.insert(processIdentifier) }
    guard incompleteProcessIdentifiers.insert(processIdentifier).inserted,
      firstFailures.count < AccessibilityInventoryTuning.maximumDiagnosticFailures else { return }
    let now = uptimeNanoseconds()
    firstFailures.append(AccessibilityScanFailure(processIdentifier: processIdentifier,
      bundleIdentifier: currentBundleIdentifier, operation: operation, errorCode: error?.rawValue,
      elapsedMilliseconds: Double(now >= applicationStartedAt ? now - applicationStartedAt : 0) / 1_000_000,
      budgetExceeded: now >= deadline))
  }
}

public protocol InventoryScanning: Sendable {
  func scan(promptForPermission: Bool) -> InventorySnapshot
}

public struct AccessibilityInventoryScanner: InventoryScanning, Sendable {
  private let assessor: IdentityAssessor
  private let messagingTimeoutSeconds: Double
  private let scanBudgetSeconds: Double

  /// Full source-window metadata without querying any application's Accessibility tree.
  public static func sourceStatusSnapshot() -> [StatusWindowState]? {
    StatusWindowInventory.read()?.concealmentStates
  }

  public init(
    assessor: IdentityAssessor = IdentityAssessor(),
    messagingTimeoutSeconds: Double = AccessibilityInventoryTuning.defaultMessagingTimeoutSeconds,
    scanBudgetSeconds: Double = AccessibilityInventoryTuning.defaultScanBudgetSeconds
  ) {
    precondition(messagingTimeoutSeconds >= AccessibilityInventoryTuning.minimumMessagingTimeoutSeconds
      && messagingTimeoutSeconds <= AccessibilityInventoryTuning.maximumMessagingTimeoutSeconds)
    precondition(AccessibilityInventoryTuning.allowedScanBudgetSeconds.contains(scanBudgetSeconds))
    self.assessor = assessor
    self.messagingTimeoutSeconds = messagingTimeoutSeconds
    self.scanBudgetSeconds = scanBudgetSeconds
  }

  public func scan(promptForPermission: Bool = false) -> InventorySnapshot {
    let startedAt = DispatchTime.now().uptimeNanoseconds
    // Swift 6 imports kAXTrustedCheckOptionPrompt as mutable global state.
    let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": promptForPermission] as CFDictionary)
    let capturedAt = Date()
    // All windows includes concealed/offscreen status items. Only metadata is
    // read; there is no window capture and no Screen Recording requirement.
    guard trusted, let windowInventory = StatusWindowInventory.read() else {
      let warning = trusted
        ? "Status-window ownership is unavailable. This snapshot must not drive changes."
        : "Accessibility is not granted. No Source Items were inspected."
      return InventorySnapshot(capturedAt: capturedAt, permission: trusted ? .granted : .denied,
        completeness: .incomplete, items: [], warnings: [warning],
        metrics: ScanMetrics(durationMilliseconds: elapsedMilliseconds(since: startedAt),
          inspectedApplicationCount: 0, sourceItemCount: 0, messagingTimeoutMilliseconds: messagingTimeoutSeconds * 1_000))
    }

    var rawItems: [RawSourceItemObservation] = []
    var warnings: [String] = []
    var inspectedApplicationCount = 0
    let issueTracker = AccessibilityScanIssueTracker(
      deadline: startedAt + UInt64(scanBudgetSeconds * 1_000_000_000)
    )
    let sourceCandidates = windowInventory.sources

    for processIdentifier in Set(sourceCandidates.map(\.processIdentifier)).sorted() {
      guard !issueTracker.scanBudgetExceeded else { break }
      inspectedApplicationCount += 1
      let applicationStartedAt = DispatchTime.now().uptimeNanoseconds
      let application = NSRunningApplication(processIdentifier: processIdentifier)
      issueTracker.beginApplication(processIdentifier, bundleIdentifier: application?.bundleIdentifier)
      defer { issueTracker.finishApplication(durationMilliseconds: elapsedMilliseconds(since: applicationStartedAt)) }
      guard let application else {
        issueTracker.markCurrentApplicationIncomplete(operation: .ownerUnavailable)
        continue
      }
      let result = observations(for: application, issueTracker: issueTracker)
      rawItems.append(contentsOf: result.items)
      if let warning = result.warning { warnings.append(warning) }
    }

    for window in unrepresentedStatusWindows(sourceCandidates, comparedTo: rawItems) {
      let application = NSRunningApplication(processIdentifier: window.processIdentifier)
      rawItems.append(RawSourceItemObservation(
        runtimeID: "\(window.processIdentifier):window:\(window.windowIdentifier)",
        processIdentifier: window.processIdentifier,
        bundleIdentifier: application?.bundleIdentifier,
        applicationName: application?.localizedName,
        role: "UnverifiedStatusWindow", frame: window.frame,
        actions: [], metadata: LiveAccessibilityMetadata(), observedOrder: rawItems.count,
        statusWindowIdentifier: window.windowIdentifier))
    }

    if issueTracker.incompleteApplicationCount > 0 {
      let names = issueTracker.incompleteProcessIdentifiers.sorted().map {
        NSRunningApplication(processIdentifier: $0)?.bundleIdentifier ?? "pid \($0)"
      }
      warnings.append(
        "\(issueTracker.incompleteApplicationCount) applications could not be "
          + "scanned completely (\(names.joined(separator: ", "))); this snapshot must not drive changes."
      )
    }

    var orderedItems = physicallyOrdered(rawItems)
    for index in orderedItems.indices {
      let match = statusWindowMatch(of: orderedItems[index], in: windowInventory.windows)
      orderedItems[index].observedOrder = index
      orderedItems[index].isOnscreen = match.isOnscreen
      orderedItems[index].statusWindowIdentifier = match.id
    }
    let classifiedItems = assessor.classify(orderedItems)
    if issueTracker.scanBudgetExceeded {
      warnings.append("The inventory scan exceeded its time budget; this snapshot must not drive changes.")
    }

    let runtimeIDs = Set(windowInventory.windows.map(\.windowIdentifier))
    let windows = windowInventory.concealmentStates
    let metrics = ScanMetrics(durationMilliseconds: elapsedMilliseconds(since: startedAt),
      inspectedApplicationCount: inspectedApplicationCount, sourceItemCount: classifiedItems.count,
      incompleteApplicationCount: issueTracker.incompleteApplicationCount,
      cannotCompleteApplicationCount: issueTracker.cannotCompleteApplicationCount,
      maximumApplicationScanMilliseconds: issueTracker.maximumApplicationScanMilliseconds,
      messagingTimeoutMilliseconds: messagingTimeoutSeconds * 1_000,
      firstFailures: issueTracker.firstFailures, budgetExceeded: issueTracker.scanBudgetExceeded)
    return InventorySnapshot(capturedAt: capturedAt, permission: .granted,
      completeness: issueTracker.snapshotIsComplete ? .complete : .incomplete, items: classifiedItems,
      statusWindowRuntimeIDs: runtimeIDs, statusWindows: windows, warnings: warnings, metrics: metrics)
  }

  private func observations(for application: NSRunningApplication, issueTracker issues: AccessibilityScanIssueTracker)
    -> (items: [RawSourceItemObservation], warning: String?) {
    func configure(_ element: AXUIElement) -> Bool {
      guard issues.currentApplicationIsComplete else { return false }
      let error = AXUIElementSetMessagingTimeout(element, Float(messagingTimeoutSeconds))
      issues.record(error, operation: .timeoutConfiguration)
      return error == .success
    }

    func read(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
      guard issues.currentApplicationIsComplete else { return nil }
      var value: CFTypeRef?
      let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
      issues.record(error)
      return error == .success ? value : nil
    }

    let pid = application.processIdentifier
    let app = AXUIElementCreateApplication(pid)
    guard configure(app), let extras = read(kAXExtrasMenuBarAttribute, of: app) else { return ([], nil) }
    guard CFGetTypeID(extras) == AXUIElementGetTypeID() else {
      issues.markCurrentApplicationIncomplete()
      return ([], nil)
    }

    // Breadth-first order is part of the runtime ID. A menu item is a leaf:
    // never request its children, which could include an open menu.
    let root = unsafeDowncast(extras, to: AXUIElement.self)
    var queue = [(root, 0)]
    var visited: Set<AXUIElement> = [root]
    var cursor = 0
    var items: [RawSourceItemObservation] = []
    while cursor < queue.count {
      let (element, depth) = queue[cursor]
      cursor += 1
      guard configure(element) else { return ([], nil) }
      let role = read(kAXRoleAttribute, of: element) as? String
      guard issues.currentApplicationIsComplete else { return ([], nil) }
      if accessibilityTraversalVisitsChildren(role: role) {
        guard depth < 5, let value = read(kAXChildrenAttribute, of: element) else { continue }
        guard CFGetTypeID(value) == CFArrayGetTypeID(),
          accessibilityTraversalCanAppend(currentCount: 0,
            additionalCount: CFArrayGetCount(unsafeDowncast(value, to: CFArray.self))),
          let children = value as? [AXUIElement] else {
          issues.markCurrentApplicationIncomplete()
          return ([], nil)
        }
        for child in children where visited.insert(child).inserted {
          guard accessibilityTraversalCanAppend(currentCount: queue.count, additionalCount: 1) else {
            issues.markCurrentApplicationIncomplete(operation: .traversal)
            return ([], nil)
          }
          queue.append((child, depth + 1))
        }
        continue
      }

      var actions: CFArray?
      let actionError = AXUIElementCopyActionNames(element, &actions)
      issues.record(actionError, operation: .actions)
      guard issues.currentApplicationIsComplete else { return ([], nil) }
      var values: CFArray?
      let error = AXUIElementCopyMultipleAttributeValues(element, MenuItemAttributes.names as CFArray, [], &values)
      guard let attributes = MenuItemAttributes(result: error, values: values, issues: issues,
        fallback: { read($0, of: element) }) else { return ([], nil) }
      items.append(RawSourceItemObservation(
        runtimeID: "\(pid):\(items.count)", processIdentifier: pid, bundleIdentifier: application.bundleIdentifier,
        applicationName: application.localizedName, role: attributes.role, subrole: attributes.subrole,
        frame: attributes.frame, actions: actionError == .success ? (actions as? [String] ?? []).sorted() : [],
        metadata: attributes.metadata, observedOrder: items.count))
    }
    guard issues.currentApplicationIsComplete else { return ([], nil) }
    guard items.isEmpty else { return (items, nil) }
    let bundle = application.bundleIdentifier ?? "pid \(pid)"
    return ([], "\(bundle) exposes AXExtrasMenuBar but no AXMenuBarItem descendants.")
  }

  private func elapsedMilliseconds(since start: UInt64) -> Double {
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    return Double(elapsed) / 1_000_000
  }
}

/// AX returns one slot per requested attribute. Unsupported slots can contain
/// CFNull or an embedded AXError even when the batch itself succeeded.
struct MenuItemAttributes {
  static let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
    kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXRoleDescriptionAttribute]

  let role: String
  let subrole: String?
  let frame: ItemFrame?
  let metadata: LiveAccessibilityMetadata

  init?(result: AXError, values: CFArray?, issues: AccessibilityScanIssueTracker, fallback: (String) -> CFTypeRef?) {
    issues.record(result)
    guard issues.currentApplicationIsComplete else { return nil }
    var attributes: [String: CFTypeRef] = [:]
    if result == .success {
      guard let values = values as? [AnyObject], values.count == Self.names.count else {
        issues.markCurrentApplicationIncomplete()
        return nil
      }
      for (name, value) in zip(Self.names, values) {
        if let ax = axValue(value, type: .axError) {
          var error = AXError.success
          guard AXValueGetValue(ax, .axError, &error) else {
            issues.markCurrentApplicationIncomplete()
            return nil
          }
          issues.record(error)
          guard issues.currentApplicationIsComplete else { return nil }
        } else if CFGetTypeID(value) != CFNullGetTypeID() {
          attributes[name] = value
        }
      }
    } else {
      // Some apps support individual reads only. Never retry a timeout.
      for name in Self.names {
        attributes[name] = fallback(name)
        guard issues.currentApplicationIsComplete else { return nil }
      }
    }
    role = attributes[kAXRoleAttribute] as? String ?? "AXUnknown"
    subrole = attributes[kAXSubroleAttribute] as? String
    frame = ItemFrame(axPosition: attributes[kAXPositionAttribute], axSize: attributes[kAXSizeAttribute])
    metadata = LiveAccessibilityMetadata(identifierCandidate: attributes[kAXIdentifierAttribute] as? String,
      title: attributes[kAXTitleAttribute] as? String, label: attributes[kAXDescriptionAttribute] as? String,
      help: attributes[kAXHelpAttribute] as? String, roleDescription: attributes[kAXRoleDescriptionAttribute] as? String)
  }
}

private func axValue(_ value: CFTypeRef?, type: AXValueType) -> AXValue? {
  guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
  let ax = unsafeDowncast(value, to: AXValue.self)
  return AXValueGetType(ax) == type ? ax : nil
}

extension ItemFrame {
  fileprivate init(_ rect: CGRect) {
    self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
  }

  public init?(axPosition: CFTypeRef?, axSize: CFTypeRef?) {
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let position = axValue(axPosition, type: .cgPoint), let dimensions = axValue(axSize, type: .cgSize),
      AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(dimensions, .cgSize, &size) else { return nil }
    self.init(x: point.x, y: point.y, width: size.width, height: size.height)
  }
}

func physicallyOrdered(_ items: [RawSourceItemObservation]) -> [RawSourceItemObservation] {
  func key(_ item: RawSourceItemObservation) -> (Double, Double, String) {
    guard let frame = item.frame, frame.isUsable else { return (.infinity, .infinity, item.runtimeID) }
    return (frame.y, frame.x, item.runtimeID)
  }
  return items.sorted { key($0) < key($1) }
}
