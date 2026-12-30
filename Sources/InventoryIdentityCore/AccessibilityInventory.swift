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
    guard let metadata = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] else { return nil }
    return Self(metadata: metadata, displays: activeDisplayFrames())
  }

  init?(metadata: [NSDictionary], displays: [CGRect]) {
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
    var ownFrames: [CGRect] = []
    var windows: [StatusWindowState] = []
    for window in metadata {
      guard let layer = window.windowLayer else { return nil }
      guard layer == statusLevel else { continue }
      guard let owner = window.windowPID, owner > 0 else { return nil }
      let rect = window.windowBounds
      // Our controls measure row height but never become inventory sources.
      if owner == ownPID {
        if let rect, ItemFrame(rect).isUsable { ownFrames.append(rect) }
        continue
      }
      guard let id = window.windowID, id > 0, let rect, let visible = window.windowIsOnscreen,
        rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width.isFinite, rect.size.height.isFinite,
        rect.size.width >= 0, rect.size.height >= 0, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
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
    let height = ownFrames.lazy.filter {
      $0.minY == display.minY && $0.maxX > display.minX && $0.maxX <= display.maxX
        && $0.height < display.height
    }.map(\.height).min()
    return (display: display, rowHeight: height)
  }
  return windows.compactMap { window in
    let frame = window.frame
    guard frame.isUsable else { return window }
    let bounds = frame.rect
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

extension RawSourceItemObservation {
  /// When a display reconnects, WindowServer can retain the previous bar
  /// height at exactly the same slot. A measured bar and the AX center must
  /// agree on one copy. Keep the ordinary window binding ambiguous.
  public func resolvingHiddenOverlap(in windows: [StatusWindowState]) -> Self {
    var result = self
    result.overlappingWindowIdentifier = nil
    guard role == "AXMenuBarItem", processIdentifier > 0, statusWindowIdentifier == nil,
      isOnscreen == false, let frame, frame.isUsable else { return result }
    let matches = windows.filter {
      $0.processIdentifier == processIdentifier && frame.overlapsStatusWindow($0.frame)
    }
    guard matches.count == 2, let first = matches.first, first.windowIdentifier != matches[1].windowIdentifier,
      first.frame.height != matches[1].frame.height,
      matches.allSatisfy({ !$0.isOnscreen && $0.menuBarRow == nil && $0.windowIdentifier > 0
        && $0.frame.x == first.frame.x && $0.frame.y == first.frame.y && $0.frame.width == first.frame.width }),
      let selected = matches.only(where: {
        $0.frame.x + $0.frame.width / 2 == frame.x + frame.width / 2
          && $0.frame.y + $0.frame.height / 2 == frame.y + frame.height / 2
      }) else { return result }
    let rows = windows.compactMap(\.menuBarRow).filter { $0.y == selected.frame.y }
    guard let row = rows.first, row.isUsable, rows.allSatisfy({ $0 == row }),
      row.height == selected.frame.height, selected.frame.x + selected.frame.width <= row.x,
      frame.x + frame.width <= row.x else { return result }
    result.overlappingWindowIdentifier = selected.windowIdentifier
    return result
  }

  /// Prefer the visible copy after a display change. A second peer on the
  /// same side proves visibility, but cannot identify a window for input.
  @inlinable public func matchingWindowIndex(in indices: Range<Int>,
    properties: (Int) -> (pid: Int32, frame: ItemFrame, visible: Bool)
  ) -> (isOnscreen: Bool?, index: Int?) {
    guard let frame, frame.isUsable else { return (nil, nil) }
    var visible: Bool?
    var match: Int?
    for index in indices {
      let candidate = properties(index)
      guard candidate.pid == processIdentifier, frame.overlapsStatusWindow(candidate.frame) else { continue }
      if candidate.visible {
        if visible == true { return (true, nil) }
        visible = true
        match = index
      } else if visible != true {
        match = visible == nil ? index : nil
        visible = false
      }
    }
    return (visible, match)
  }
}

extension ItemFrame {
  /// Status-level panels taller than two icon rows cannot be item windows.
  @inlinable func overlapsStatusWindow(_ window: ItemFrame) -> Bool {
    window.isUsable && window.height <= 2 * height && x < window.maxX && maxX > window.x
      && y < window.maxY && maxY > window.y
  }
}

func statusWindowMatch(of item: RawSourceItemObservation, in windows: [StatusWindowState])
  -> (isOnscreen: Bool?, id: UInt32?) {
  let match = item.matchingWindowIndex(in: windows.indices) { i in
    (windows[i].processIdentifier, windows[i].frame, windows[i].isOnscreen)
  }
  return (match.isOnscreen, match.index.map { windows[$0].windowIdentifier })
}

func unrepresentedStatusWindows(
  _ windows: [StatusWindowState], comparedTo items: [RawSourceItemObservation]
) -> [StatusWindowState] {
  // An overlap covers a window even when ambiguous. Determine the AX row
  // from every covered window before deciding which unmatched copies to keep.
  var activeRow: ItemFrame?
  var conflictingRows = false
  let byOwner = Dictionary(grouping: items, by: \.processIdentifier)
  let unmatched = windows.filter { window in
    if byOwner[window.processIdentifier]?.contains(where: {
      guard let frame = $0.frame else { return false }
      return frame.isUsable && frame.overlapsStatusWindow(window.frame)
    }) == true {
      if let row = window.menuBarRow {
        if let activeRow, activeRow != row { conflictingRows = true }
        activeRow = row
      }
      return false
    }
    return window.isOnscreen
  }
  guard !unmatched.isEmpty else { return [] }
  if conflictingRows { activeRow = nil }
  let rows = items.compactMap(\.frame).filter(\.isUsable)
  // A clipped primary has no measured row of its own. At this point raw AX
  // observations don't yet carry window IDs, so establish the binding here.
  func mirrorsClippedPrimary(_ mirror: StatusWindowState, on activeRow: ItemFrame) -> Bool {
    let owner = mirror.processIdentifier
    guard let sources = byOwner[owner], sources.count == 1, let source = sources.first,
      source.role == "AXMenuBarItem" else { return false }
    let owned = copies[owner] ?? []
    guard let id = statusWindowMatch(of: source, in: owned).id,
      source.statusWindowIdentifier.map({ $0 == id }) ?? true,
      let primary = owned.first(where: { $0.windowIdentifier == id }),
      !primary.isOnscreen, activeRow.contains(primary.frame),
      primary.frame.y == activeRow.y, primary.frame.height == activeRow.height,
      owned.hasUniqueWindowIDs else { return false }
    return owned.allSatisfy { window in
      if window.windowIdentifier == id { return true }
      guard let row = window.menuBarRow, row != activeRow else { return false }
      return window.isOnscreen && row.contains(window.frame) && window.frame.width == primary.frame.width
        && owned.only(where: { $0.menuBarRow == row }) != nil
    }
  }
  let copies = activeRow == nil ? [:] : Dictionary(grouping: windows, by: \.processIdentifier)
  return unmatched.compactMap { window in
    if let activeRow, let row = window.menuBarRow, row != activeRow,
      copies[window.processIdentifier]?.contains(where: {
        $0.menuBarRow == activeRow && $0.frame.width == window.frame.width
      }) == true || mirrorsClippedPrimary(window, on: activeRow) { return nil }
    // Clip vertical padding to the first overlapping AX row. Unknown rows
    // retain their full protected frame.
    let overlapping = rows.lazy.filter { $0.y < window.frame.maxY && $0.maxY > window.frame.y }
    guard rows.isEmpty || overlapping.contains(where: { window.frame.height <= 2 * $0.height }) else { return nil }
    let row = overlapping.first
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

    let windowsByOwner = Dictionary(grouping: windowInventory.windows, by: \.processIdentifier)
    var orderedItems = physicallyOrdered(rawItems)
    for index in orderedItems.indices {
      let item = orderedItems[index]
      let match = statusWindowMatch(of: item, in: windowsByOwner[item.processIdentifier] ?? [])
      orderedItems[index].observedOrder = index
      orderedItems[index].isOnscreen = match.isOnscreen
      orderedItems[index].statusWindowIdentifier = match.id
      if match.isOnscreen == false, match.id == nil {
        orderedItems[index] = orderedItems[index].resolvingHiddenOverlap(in: windowInventory.sources)
      }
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
        applicationName: application.localizedName, role: attributes.role,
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
  static let names = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute,
    kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]

  let role: String
  let frame: ItemFrame?
  let metadata: LiveAccessibilityMetadata

  init?(result: AXError, values: CFArray?, issues: AccessibilityScanIssueTracker, fallback: (String) -> CFTypeRef?) {
    issues.record(result)
    guard issues.currentApplicationIsComplete else { return nil }
    // Keep AX's positional results. Unsupported slots stay empty, and a
    // timeout stops individual fallback reads immediately.
    let slots = result == .success ? values as NSArray? : nil
    if result == .success && slots?.count != Self.names.count {
      issues.markCurrentApplicationIncomplete()
      return nil
    }
    func value(_ index: Int) -> CFTypeRef? {
      guard issues.currentApplicationIsComplete else { return nil }
      guard let slots else { return fallback(Self.names[index]) }
      let value = slots[index] as CFTypeRef
      guard let ax = axValue(value, type: .axError) else { return value is NSNull ? nil : value }
      var error = AXError.success
      if AXValueGetValue(ax, .axError, &error) { issues.record(error) }
      else { issues.markCurrentApplicationIncomplete() }
      return nil
    }
    role = value(0) as? String ?? "AXUnknown"
    frame = ItemFrame(axPosition: value(1), axSize: value(2))
    metadata = LiveAccessibilityMetadata(identifierCandidate: value(3) as? String,
      title: value(4) as? String, label: value(5) as? String, help: value(6) as? String)
    guard issues.currentApplicationIsComplete else { return nil }
  }
}

private func axValue(_ value: CFTypeRef?, type: AXValueType) -> AXValue? {
  guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
  let ax = unsafeDowncast(value, to: AXValue.self)
  return AXValueGetType(ax) == type ? ax : nil
}

extension ItemFrame {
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
