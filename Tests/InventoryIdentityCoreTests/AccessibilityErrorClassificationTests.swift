import ApplicationServices
import Foundation
import Testing

@testable import InventoryIdentityCore

@Suite("Accessibility scan error classification")
struct AccessibilityErrorClassificationTests {
  @Test("A repeated native window ID invalidates the index even across different owners")
  func repeatedWindowIDs() {
    let frame = ItemFrame(x: 0, y: 0, width: 24, height: 24)
    let first = StatusWindowState(processIdentifier: 1, windowIdentifier: 10, frame: frame, isOnscreen: true)
    let other = StatusWindowState(processIdentifier: 2, windowIdentifier: 10, frame: frame, isOnscreen: false)
    #expect([first].indexedByWindowID()?[10] == first)
    for duplicate in [first, other] {
      #expect(![first, duplicate].hasUniqueWindowIDs)
      #expect([first, duplicate].indexedByWindowID() == nil)
    }
  }

  @Test("Batch reads keep attribute positions across unsupported and empty values")
  func batchValues() throws {
    let tracker = AccessibilityScanIssueTracker()
    tracker.beginApplication(100)
    var point = CGPoint(x: 100, y: 1)
    var size = CGSize(width: 20, height: 22)
    var unsupported = AXError.attributeUnsupported
    let values: [String: AnyObject] = [
      kAXRoleAttribute: kAXMenuBarItemRole as NSString,
      kAXPositionAttribute: try #require(AXValueCreate(.cgPoint, &point)),
      kAXSizeAttribute: try #require(AXValueCreate(.cgSize, &size)),
      kAXIdentifierAttribute: "item" as NSString,
      kAXTitleAttribute: try #require(AXValueCreate(.axError, &unsupported)),
      kAXDescriptionAttribute: "label" as NSString,
    ]
    let slots = MenuItemAttributes.names.map { values[$0] ?? NSNull() } as CFArray
    let batch = MenuItemAttributes(result: .success, values: slots, issues: tracker) { _ in
      Issue.record("A partial batch must not trigger extra reads")
      return nil
    }
    let item = try #require(batch)
    #expect(item.frame == ItemFrame(x: 100, y: 1, width: 20, height: 22))
    #expect(item.role == kAXMenuBarItemRole)
    #expect(!MenuItemAttributes.names.contains(kAXSubroleAttribute))
    #expect(!MenuItemAttributes.names.contains(kAXRoleDescriptionAttribute))
    #expect(item.metadata == LiveAccessibilityMetadata(identifierCandidate: "item", label: "label"))
    #expect(tracker.snapshotIsComplete)
  }

  @Test("Malformed and timed-out batches invalidate the scan without retries")
  func failedBatch() throws {
    var timeout = AXError.cannotComplete
    let failure = try #require(AXValueCreate(.axError, &timeout))
    var slots = [AnyObject](repeating: NSNull(), count: MenuItemAttributes.names.count)
    slots[slots.count - 1] = failure
    let cases: [(AXError, CFArray?)] = [(.success, slots as CFArray), (.cannotComplete, nil), (.success, [] as CFArray)]
    for (result, values) in cases {
      let tracker = AccessibilityScanIssueTracker()
      tracker.beginApplication(100)
      let item = MenuItemAttributes(result: result, values: values, issues: tracker) { _ in
        Issue.record("A failed read must not retry")
        return nil
      }
      #expect(item == nil)
      #expect(!tracker.snapshotIsComplete)
      #expect(tracker.cannotCompleteApplicationCount == (values.map { CFArrayGetCount($0) } == 0 ? 0 : 1))
    }
  }

  @Test("Apps without batch support fall back to bounded individual reads")
  func unsupportedBatch() {
    let tracker = AccessibilityScanIssueTracker()
    tracker.beginApplication(100)
    var reads = 0
    let item = MenuItemAttributes(result: .notImplemented, values: nil, issues: tracker) { _ in
      reads += 1
      if reads == 2 { tracker.record(.cannotComplete) }
      return nil
    }
    #expect(item == nil)
    #expect(reads == 2)
    #expect(!tracker.snapshotIsComplete)
  }

  @Test("Every timeout-configuration failure invalidates the snapshot")
  func configurationFailuresAreStrict() {
    let failures: [AXError] = [
      .failure,
      .illegalArgument,
      .invalidUIElement,
      .invalidUIElementObserver,
      .cannotComplete,
      .attributeUnsupported,
      .actionUnsupported,
      .notificationUnsupported,
      .notImplemented,
      .notificationAlreadyRegistered,
      .notificationNotRegistered,
      .apiDisabled,
      .noValue,
      .parameterizedAttributeUnsupported,
      .notEnoughPrecision,
    ]

    #expect(
      failures.allSatisfy {
        accessibilityErrorRequiresIncompleteSnapshot(
          $0,
          for: .timeoutConfiguration
        )
      }
    )
    #expect(
      !accessibilityErrorRequiresIncompleteSnapshot(
        .success,
        for: .timeoutConfiguration
      )
    )
  }

  @Test("Ordinary unsupported attributes remain valid absences")
  func unsupportedAttributesAreNotTransientFailures() {
    #expect(
      !accessibilityErrorRequiresIncompleteSnapshot(
        .attributeUnsupported,
        for: .message
      )
    )
    #expect(
      accessibilityErrorRequiresIncompleteSnapshot(
        .cannotComplete,
        for: .message
      )
    )
  }

  @Test("A fatal message stops the current application scan")
  func fatalMessageStopsCurrentApplication() {
    let tracker = AccessibilityScanIssueTracker()
    tracker.beginApplication(100)

    tracker.record(.attributeUnsupported)
    #expect(tracker.currentApplicationIsComplete)

    tracker.record(.cannotComplete)
    #expect(!tracker.currentApplicationIsComplete)
    #expect(tracker.incompleteApplicationCount == 1)
    #expect(tracker.cannotCompleteApplicationCount == 1)

    tracker.finishApplication(durationMilliseconds: 10)
    tracker.beginApplication(200)
    #expect(tracker.currentApplicationIsComplete)
  }

  @Test("Descendant traversal cannot exceed its fixed budget")
  func traversalBudgetIsBounded() {
    let limit = AccessibilityInventoryTuning.maximumDescendantCount

    #expect(
      accessibilityTraversalCanAppend(
        currentCount: limit - 1,
        additionalCount: 1
      )
    )
    #expect(
      !accessibilityTraversalCanAppend(
        currentCount: limit,
        additionalCount: 1
      )
    )
    #expect(
      !accessibilityTraversalCanAppend(
        currentCount: limit - 1,
        additionalCount: 2
      )
    )
  }

  @Test("Inventory stops at status icons without inspecting their popup menus")
  func statusIconsAreTraversalLeaves() {
    #expect(!accessibilityTraversalVisitsChildren(role: kAXMenuBarItemRole as String))
    #expect(accessibilityTraversalVisitsChildren(role: kAXMenuBarRole as String))
    #expect(accessibilityTraversalVisitsChildren(role: "AXGroup"))
    #expect(accessibilityTraversalVisitsChildren(role: nil))
  }

  @Test("The whole-scan deadline stops further messages and invalidates partial inventory")
  func scanDeadlineStopsWork() {
    var now: UInt64 = 0
    let tracker = AccessibilityScanIssueTracker(deadline: 2_000_000_000, uptimeNanoseconds: { now })
    tracker.beginApplication(100)
    now = 1_999_999_999
    #expect(tracker.currentApplicationIsComplete)
    #expect(tracker.snapshotIsComplete)

    now = 2_000_000_000
    #expect(tracker.scanBudgetExceeded)
    #expect(!tracker.currentApplicationIsComplete)
    #expect(!tracker.snapshotIsComplete)
    #expect(tracker.incompleteApplicationCount == 1)
    #expect(tracker.cannotCompleteApplicationCount == 0)
  }

  @Test("A deadline between applications cannot label a partial scan complete")
  func scanDeadlineBetweenApplications() {
    var now: UInt64 = 0
    let tracker = AccessibilityScanIssueTracker(deadline: 2_000_000_000, uptimeNanoseconds: { now })
    tracker.beginApplication(100)
    tracker.finishApplication(durationMilliseconds: 10)
    #expect(tracker.snapshotIsComplete)

    now = 2_000_000_000
    #expect(!tracker.snapshotIsComplete)
    #expect(tracker.incompleteApplicationCount == 0)
  }

  @Test("Inventory selects status-window owners including offscreen items, never unrelated apps")
  func selectsStatusWindowOwners() {
    let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
    let windows: [[String: Any]] = [
      windowMetadata(owner: 100, identifier: 1, onscreen: false),
      windowMetadata(owner: 100, identifier: 2),
      windowMetadata(owner: 200, identifier: 3),
      [kCGWindowLayer as String: 0, kCGWindowOwnerPID as String: 300],
    ]
    let statusWindows = statusWindowObservations(in: windows)
    #expect(Set(statusWindows?.map(\.processIdentifier) ?? []) == [100, 200])
    #expect(Set(statusWindows?.map(\.windowIdentifier) ?? []) == [1, 2, 3])
    #expect(statusWindowObservations(in: nil) == nil)
    #expect(statusWindowObservations(in: [[kCGWindowLayer as String: statusLevel]]) == nil)
    #expect(statusWindowObservations(in: []) == [])
  }

  @Test("Panel-only owners cannot poison discovery; real and concealed items on every display remain candidates")
  func excludesConclusivePanelOwners() throws {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let external = CGRect(x: -495, y: -1440, width: 2560, height: 1440)
    let own = ProcessInfo.processInfo.processIdentifier
    func window(_ owner: Int32, _ id: Int, _ frame: CGRect, visible: Bool = true) -> [String: Any] {
      var result = windowMetadata(owner: Int(owner), identifier: id, onscreen: visible)
      result[kCGWindowBounds as String] = frame.dictionaryRepresentation
      return result
    }
    let metadata = [
      window(own, 10, CGRect(x: 1500, y: 0, width: 24, height: 37)),
      window(own, 11, CGRect(x: 1800, y: -1440, width: 24, height: 24)),
      window(own, 12, CGRect(x: 1000, y: 0, width: 300, height: 200)),
      window(100, 1, CGRect(x: 1300, y: 0, width: 24, height: 37)),
      window(200, 2, CGRect(x: 0, y: 0, width: 1728, height: 1000)),
      window(300, 3, CGRect(x: 400, y: 400, width: 400, height: 200)),
      window(100, 4, CGRect(x: 0, y: 0, width: 1728, height: 1000)),
      window(400, 5, CGRect(x: -2000, y: 0, width: 24, height: 37), visible: false),
      window(500, 6, CGRect(x: 1200, y: -1440, width: 24, height: 24)),
    ]
    let candidates = try #require(StatusWindowInventory(metadata: metadata as [NSDictionary],
      displays: [main, external, external])).sources
    #expect(candidates.map(\.windowIdentifier) == [1, 5, 6])
    #expect(Set(candidates.map(\.processIdentifier)) == [100, 400, 500])
    #expect(unrepresentedStatusWindows(candidates, comparedTo: []).map(\.windowIdentifier) == [1, 6])
  }

  @Test("Unknown display rows retain possible sources instead of guessing their height")
  func unknownMenuRowsRemainCandidates() throws {
    let own = ProcessInfo.processInfo.processIdentifier
    let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    var panel = windowMetadata(owner: 200, identifier: 2)
    panel[kCGWindowBounds as String] = CGRect(x: 400, y: 400, width: 400, height: 200).dictionaryRepresentation
    var ownPopover = windowMetadata(owner: Int(own), identifier: 3)
    ownPopover[kCGWindowBounds as String] = CGRect(x: 1000, y: 37, width: 300, height: 200).dictionaryRepresentation
    let metadata = [windowMetadata(owner: 100, identifier: 1), panel, ownPopover]
    let windows = try #require(statusWindowObservations(in: metadata))
    #expect(StatusWindowInventory(metadata: metadata as [NSDictionary],
      displays: [display])?.sources == windows)
    #expect(StatusWindowInventory(metadata: metadata as [NSDictionary],
      displays: [])?.sources == windows)
    var malformedOwnWindow = ownPopover
    malformedOwnWindow[kCGWindowBounds as String] = CGRect(x: Double.nan, y: 0, width: 24, height: 37).dictionaryRepresentation
    #expect(StatusWindowInventory(metadata: (metadata + [malformedOwnWindow]) as [NSDictionary],
      displays: [display])?.sources == windows)
    var clippedControl = ownPopover
    clippedControl[kCGWindowBounds as String] = CGRect(x: 1710, y: 0, width: 36, height: 24).dictionaryRepresentation
    #expect(StatusWindowInventory(metadata: (metadata + [clippedControl]) as [NSDictionary],
      displays: [display])?.sources == windows)
  }

  @Test("A lower display's concealed item remains trackable over a neighboring desktop")
  func concealedItemOnOffsetDisplay() throws {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let lower = CGRect(x: 1728, y: 356, width: 1920, height: 1080)
    let right = CGRect(x: 3648, y: 0, width: 1728, height: 1117)
    let own = Int(ProcessInfo.processInfo.processIdentifier)
    func window(_ owner: Int, _ id: Int, x: CGFloat, y: CGFloat = 356, height: CGFloat = 24,
      visible: Bool = false) -> [String: Any] {
      var result = windowMetadata(owner: owner, identifier: id, onscreen: visible)
      result[kCGWindowBounds as String] = CGRect(x: x, y: y, width: 32, height: height).dictionaryRepresentation
      return result
    }
    let metadata = [
      window(own, 10, x: 1500, y: 0, height: 37, visible: true),
      window(own, 11, x: 3200, visible: true),
      window(own, 12, x: 5100, y: 0, height: 37, visible: true),
      window(100, 1, x: 1080),
      window(200, 2, x: 1080, visible: true),
      window(200, 3, x: 1080, y: 357),
      window(200, 4, x: 1080, height: 25),
      window(200, 5, x: 3800), // Right of the lower display, outside its concealment path.
    ]
    let inventory = try #require(StatusWindowInventory(metadata: metadata as [NSDictionary], displays: [main, lower, right]))
    let states = inventory.concealmentStates
    #expect(states.map(\.windowIdentifier) == [1])
    let concealed = try #require(states.first)
    #expect(!concealed.isOnscreen)
    #expect(concealed.menuBarRow == nil)
  }

  @Test("Concealment baselines ignore unrelated panels but retain genuine source changes")
  func panelsDoNotInvalidateConcealmentBaseline() throws {
    let own = Int(ProcessInfo.processInfo.processIdentifier)
    let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    func metadata(panel: CGRect? = nil, sourceX: CGFloat = 1300) -> [[String: Any]] {
      var control = windowMetadata(owner: own, identifier: 10)
      control[kCGWindowBounds as String] = CGRect(x: 1500, y: 0, width: 24, height: 37).dictionaryRepresentation
      var source = windowMetadata(owner: 100, identifier: 1)
      source[kCGWindowBounds as String] = CGRect(x: sourceX, y: 0, width: 24, height: 37).dictionaryRepresentation
      var result = [control, source]
      if let panel {
        var preview = windowMetadata(owner: 100, identifier: 2)
        preview[kCGWindowBounds as String] = panel.dictionaryRepresentation
        result.append(preview)
      }
      return result
    }
    func inventory(_ metadata: [[String: Any]], displays: [CGRect] = [display]) throws -> StatusWindowInventory {
      try #require(StatusWindowInventory(metadata: metadata as [NSDictionary], displays: displays))
    }
    let baseline = try inventory(metadata()).concealmentStates
    for panel in [CGRect(x: 24, y: 19, width: 1680, height: 1079),
      CGRect(x: 400, y: 400, width: 400, height: 200)] {
      let changed = try inventory(metadata(panel: panel))
      #expect(changed.windows.count == 2, "Raw windows remain available for diagnostics.")
      #expect(changed.concealmentStates == baseline)
      #expect(try inventory(metadata(panel: panel), displays: []).concealmentStates.count == 2,
        "Unknown rows must retain possible sources.")
    }
    #expect(try inventory(metadata(sourceX: 1320)).concealmentStates != baseline)
  }

  @Test("Unexposed visible status windows are Protected; offscreen identities remain trackable")
  func unexposedStatusWindowsAreProtected() throws {
    let windows = try #require(statusWindowObservations(in: [
      windowMetadata(owner: 100, identifier: 1),
      windowMetadata(owner: 200, identifier: 2, x: 1050),
      windowMetadata(owner: 300, identifier: 3, onscreen: false),
    ]))
    let known = RawSourceItemObservation(
      runtimeID: "100:0", processIdentifier: 100, bundleIdentifier: "example.known",
      applicationName: "Known", role: "AXMenuBarItem",
      frame: ItemFrame(x: 1000, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    let fallback = try #require(unrepresentedStatusWindows(windows, comparedTo: [known]).first)
    #expect(unrepresentedStatusWindows(windows, comparedTo: [known]).count == 1)
    #expect(fallback.windowIdentifier == 2)
    #expect(fallback.frame == ItemFrame(x: 1050, y: 0, width: 24, height: 24))
    #expect(Set(windows.map(\.windowIdentifier)).contains(3))

    let raw = RawSourceItemObservation(
      runtimeID: "200:window:2", processIdentifier: 200, bundleIdentifier: "example.unexposed",
      applicationName: "Unexposed", role: "UnverifiedStatusWindow", frame: fallback.frame,
      actions: [], metadata: LiveAccessibilityMetadata(), observedOrder: 1)
    #expect(IdentityAssessor().classify([raw]).first?.manageability == .protected)
  }

  @Test("Timeout placeholders use the AX display while native checks retain both measured windows",
    arguments: [false, true])
  func timeoutMirrors(sideBySide: Bool) throws {
    let own = Int(ProcessInfo.processInfo.processIdentifier)
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let other = CGRect(x: sideBySide ? 1728 : -700, y: sideBySide ? 0 : -1692, width: 3008, height: 1692)
    func window(_ owner: Int, _ id: Int, x: CGFloat, on display: CGRect) -> [String: Any] {
      var result = windowMetadata(owner: owner, identifier: id)
      result[kCGWindowBounds as String] = CGRect(x: display.minX + x, y: display.minY,
        width: 34, height: display == main ? 37 : 24).dictionaryRepresentation
      return result
    }
    var separator = windowMetadata(owner: own, identifier: 12, onscreen: false)
    separator[kCGWindowBounds as String] = CGRect(x: other.minX - 598, y: other.minY,
      width: 1938, height: 24).dictionaryRepresentation
    let metadata = [
      window(own, 10, x: 1331, on: main), window(own, 11, x: 2609, on: other),
      separator, // On aligned displays the expanded separator stretches across the taller main row.
      window(100, 1, x: 1300, on: main), window(100, 2, x: 2578, on: other),
      window(102, 3, x: 1196, on: main), window(102, 4, x: 2474, on: other),
    ]
    let inventory = try #require(StatusWindowInventory(metadata: metadata as [NSDictionary], displays: [main, other]))
    let states = inventory.concealmentStates
    #expect(states.map(\.windowIdentifier) == [1, 2, 3, 4])
    #expect(states.compactMap(\.menuBarRow).count == 4)
    for (index, expected) in [(0, UInt32(3)), (1, UInt32(4))] {
      let known = RawSourceItemObservation(runtimeID: "100:0", processIdentifier: 100,
        bundleIdentifier: "example.known", applicationName: nil, role: "AXMenuBarItem",
        frame: states[index].frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0)
      let protected = unrepresentedStatusWindows(inventory.sources, comparedTo: [known])
      #expect(protected.map(\.windowIdentifier) == [expected])
    }
  }

  @Test("Aligned rows distinguish a clipped AX singleton's mirror from unverified siblings")
  func alignedClippedMirror() {
    let main = ItemFrame(x: 0, y: 0, width: 1728, height: 37)
    let other = ItemFrame(x: 1728, y: 0, width: 1920, height: 24)
    func window(_ id: UInt32, _ x: Double, row: ItemFrame?, width: Double = 32) -> StatusWindowState {
      StatusWindowState(processIdentifier: id == 1 ? 100 : 200, windowIdentifier: id,
        frame: ItemFrame(x: x, y: 0, width: width, height: row?.height ?? 37),
        isOnscreen: row != nil, menuBarRow: row)
    }
    func raw(_ window: StatusWindowState) -> RawSourceItemObservation {
      RawSourceItemObservation(runtimeID: String(window.windowIdentifier), processIdentifier: window.processIdentifier,
        bundleIdentifier: "example.\(window.processIdentifier)", applicationName: nil, role: "AXMenuBarItem",
        frame: window.frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    }
    let anchor = window(1, 1200, row: main)
    let clipped = window(10, 873, row: nil)
    let mirror = window(11, 2791, row: other)
    let items = [raw(anchor), raw(clipped)]
    let windows = [anchor, clipped, mirror]
    #expect(unrepresentedStatusWindows(windows, comparedTo: items).isEmpty)
    #expect(unrepresentedStatusWindows([clipped, mirror], comparedTo: [raw(clipped)])
      .map(\.windowIdentifier) == [11])
    #expect(unrepresentedStatusWindows(windows + [window(12, 2900, row: other)], comparedTo: items).count == 2)
    #expect(unrepresentedStatusWindows(windows + [window(12, 873, row: nil)], comparedTo: items).count == 1)
    let different = window(11, 2791, row: other, width: 35)
    #expect(unrepresentedStatusWindows([anchor, clipped, different], comparedTo: items).count == 1)
  }

  @Test("Status windows on another display's menu bar are not unexposed sources")
  func ignoresOtherDisplayStatusWindows() throws {
    var secondDisplay = windowMetadata(owner: 200, identifier: 2, x: 1300)
    secondDisplay[kCGWindowBounds as String] = CGRect(x: 1300, y: -1440, width: 24, height: 24).dictionaryRepresentation
    let windows = try #require(statusWindowObservations(in: [
      windowMetadata(owner: 100, identifier: 1), secondDisplay,
    ]))
    let known = RawSourceItemObservation(
      runtimeID: "100:0", processIdentifier: 100, bundleIdentifier: "example.known",
      applicationName: "Known", role: "AXMenuBarItem",
      frame: ItemFrame(x: 1000, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    #expect(unrepresentedStatusWindows(windows, comparedTo: [known]).isEmpty)
    #expect(unrepresentedStatusWindows(windows, comparedTo: []).map(\.windowIdentifier) == [1, 2])

    // A display-sized status-level panel of a known app is not an unexposed item.
    var panel = windowMetadata(owner: 100, identifier: 5)
    panel[kCGWindowBounds as String] = CGRect(x: 0, y: 0, width: 1700, height: 1000).dictionaryRepresentation
    let withPanel = try #require(statusWindowObservations(in: [windowMetadata(owner: 100, identifier: 1), panel]))
    #expect(unrepresentedStatusWindows(withPanel, comparedTo: [known]).isEmpty)
  }

  @Test("Opening our own status-level popover cannot change source owners, fallbacks, or runtime IDs")
  func excludesOwnPopoverFromInventory() throws {
    let ownOwner = Int(ProcessInfo.processInfo.processIdentifier)
    let sourceOwner = ownOwner == 100 ? 200 : 100
    let baseline = [
      windowMetadata(owner: sourceOwner, identifier: 1),
      windowMetadata(owner: ownOwner, identifier: 2),
    ]
    var popover = windowMetadata(owner: ownOwner, identifier: 3)
    popover[kCGWindowBounds as String] = CGRect(x: 1000, y: 24, width: 300, height: 200).dictionaryRepresentation
    let before = try #require(statusWindowObservations(in: baseline))
    let after = try #require(statusWindowObservations(in: baseline + [popover]))
    #expect(before == after)
    #expect(Set(after.map(\.processIdentifier)) == [Int32(sourceOwner)])
    #expect(Set(after.map(\.windowIdentifier)) == [1])
    #expect(unrepresentedStatusWindows(after, comparedTo: []).map(\.windowIdentifier) == [1])
  }

  @Test("Malformed status metadata cannot silently erase a source window")
  func rejectsMalformedStatusMetadata() throws {
    let valid = windowMetadata(owner: 100, identifier: 1)
    let invalidValues: [(String, Any)] = [
      (kCGWindowIsOnscreen as String, "true"),
      (kCGWindowIsOnscreen as String, 1),
      (kCGWindowOwnerPID as String, 0),
      (kCGWindowOwnerPID as String, Int(Int32.max) + 1),
      (kCGWindowNumber as String, Int(UInt32.max) + 1),
      (kCGWindowNumber as String, 0),
      (kCGWindowBounds as String, CGRect.zero.dictionaryRepresentation),
      (kCGWindowBounds as String, CGRect(x: Double.infinity, y: 0, width: 24, height: 24).dictionaryRepresentation),
    ]
    for (key, value) in invalidValues {
      var malformed = valid
      malformed[key] = value
      #expect(statusWindowObservations(in: [malformed]) == nil)
    }
    var offscreen = valid
    offscreen.removeValue(forKey: kCGWindowIsOnscreen as String)
    #expect(try #require(statusWindowObservations(in: [offscreen])?.first).isOnscreen == false)
  }

  @Test("Empty offscreen DockDoor windows do not invalidate the menu-bar inventory")
  func ignoresEmptyOffscreenWindows() throws {
    let baseline = [windowMetadata(owner: 100, identifier: 1)]
    let before = try #require(statusWindowObservations(in: baseline))
    for size in [CGSize.zero, CGSize(width: 0, height: 24), CGSize(width: 24, height: 0)] {
      for visibility in [false as Bool?, nil] {
        var placeholder = windowMetadata(owner: 200, identifier: 2, onscreen: false)
        placeholder[kCGWindowBounds as String] = CGRect(origin: CGPoint(x: 0, y: 1117), size: size).dictionaryRepresentation
        placeholder[kCGWindowIsOnscreen as String] = visibility
        let after = try #require(statusWindowObservations(in: baseline + [placeholder]))
        #expect(after == before)
        #expect(Set(after.map(\.windowIdentifier)) == [1])
        #expect(unrepresentedStatusWindows(after, comparedTo: []).map(\.windowIdentifier) == [1])
        placeholder[kCGWindowIsOnscreen as String] = true
        #expect(statusWindowObservations(in: baseline + [placeholder]) == nil)
      }
    }
  }

  @Test("Empty offscreen windows still require valid ownership, visibility, and finite nonnegative bounds")
  func rejectsMalformedOffscreenWindows() {
    var placeholder = windowMetadata(owner: 200, identifier: 2, onscreen: false)
    placeholder[kCGWindowBounds as String] = CGRect(x: 0, y: 1117, width: 0, height: 0).dictionaryRepresentation
    let invalidValues: [(String, Any)] = [
      (kCGWindowOwnerPID as String, 0),
      (kCGWindowNumber as String, 0),
      (kCGWindowIsOnscreen as String, "false"),
      (kCGWindowBounds as String, ["X": 0]),
      (kCGWindowBounds as String, CGRect(x: Double.infinity, y: 1117, width: 0, height: 0).dictionaryRepresentation),
      (kCGWindowBounds as String, CGRect(x: 0, y: 1117, width: -1, height: 0).dictionaryRepresentation),
      (kCGWindowBounds as String, CGRect(x: 0, y: 1117, width: 0, height: -1).dictionaryRepresentation),
    ]
    for (key, value) in invalidValues {
      var malformed = placeholder
      malformed[key] = value
      #expect(statusWindowObservations(in: [malformed]) == nil)
    }
  }

  @Test("Visible-looking AX geometry inherits visibility only from overlapping windows of its owner")
  func distinguishesOffscreenAXGeometry() throws {
    let item = RawSourceItemObservation(
      runtimeID: "100:0", processIdentifier: 100, bundleIdentifier: "example.source",
      applicationName: "Source", role: "AXMenuBarItem",
      frame: ItemFrame(x: 1000, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0)
    var panel = windowMetadata(owner: 100, identifier: 5) // Same app, display-sized status-level panel.
    panel[kCGWindowBounds as String] = CGRect(x: 0, y: 0, width: 1700, height: 1000).dictionaryRepresentation
    let unrelated = [
      windowMetadata(owner: 200, identifier: 2), // Same position, different app.
      windowMetadata(owner: 100, identifier: 3, x: 3000), // Same app, another display.
      panel,
    ]
    let offscreen = try #require(statusWindowObservations(in:
      [windowMetadata(owner: 100, identifier: 1, onscreen: false)] + unrelated))
    #expect(statusWindowMatch(of: item, in: offscreen) == (false, 1))
    let visible = try #require(statusWindowObservations(in:
      [windowMetadata(owner: 100, identifier: 4)]))
    #expect(statusWindowMatch(of: item, in: offscreen + visible) == (true, 4))
    #expect(statusWindowMatch(of: item, in: visible + offscreen) == (true, 4))
    #expect(statusWindowMatch(of: item, in: visible + visible) == (true, nil))
    #expect(statusWindowMatch(of: item, in: offscreen + offscreen) == (false, nil))
    #expect(statusWindowMatch(of: item,
      in: try #require(statusWindowObservations(in: unrelated))) == (nil, nil))
  }

  @Test("Legacy observations decode with unknown runtime visibility")
  func legacyVisibilityIsUnknown() throws {
    let legacy = Data(#"{"runtimeID":"100:0","processIdentifier":100,"role":"AXMenuBarItem","actions":[],"metadata":{},"observedOrder":0}"#.utf8)
    let observation = try JSONDecoder().decode(RawSourceItemObservation.self, from: legacy)
    #expect(observation.isOnscreen == nil)
  }

  private func statusWindowObservations(in metadata: [[String: Any]]?) -> [StatusWindowState]? {
    metadata.flatMap { StatusWindowInventory(metadata: $0 as [NSDictionary], displays: [])?.windows }
  }

  private func windowMetadata(owner: Int, identifier: Int, x: Double = 1000, onscreen: Bool = true) -> [String: Any] {
    [kCGWindowLayer as String: Int(CGWindowLevelForKey(.statusWindow)),
     kCGWindowOwnerPID as String: owner, kCGWindowNumber as String: identifier,
     kCGWindowIsOnscreen as String: onscreen,
     kCGWindowBounds as String: CGRect(x: x, y: -1, width: 24, height: 42).dictionaryRepresentation]
  }
}
