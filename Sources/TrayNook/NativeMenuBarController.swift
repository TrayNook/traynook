import AppKit
import ApplicationServices
import InventoryIdentityCore
import os

/// Native decisions are logged so a failed run can be read back with
/// `log show --predicate 'subsystem BEGINSWITH "io.github.mahenzon.TrayNook"'`.
let nativeLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "io.github.mahenzon.TrayNook", category: "native")

/// Only a uniquely observed obstacle from final validation can be watched.
/// These bindings are memory-only and can never authorize hiding an item.
struct ConcealmentObstacle: Equatable {
  let owner: String
  let pid: Int32
  let window: UInt32

  private struct Peer: Equatable {
    let primary: StatusWindowState
    let identifier: String?
    let copies: Set<StatusWindowState>
  }

  private let originalIDs: Set<UInt32>
  private let visiblePeers: [Peer]

  func tracks(_ window: StatusWindowState) -> Bool {
    window.processIdentifier == pid || originalIDs.contains(window.windowIdentifier)
  }

  @MainActor init?(_ item: ClassifiedSourceItem, windows: [StatusWindowState],
    items: [ClassifiedSourceItem], boundary: ItemFrame, safeFrame: ItemFrame) {
    let source = item.observation
    guard let bundle = source.bundleIdentifier, !bundle.isEmpty, source.processIdentifier > 0,
      let id = source.statusWindowIdentifier, id > 0, source.isOnscreen == true,
      let primary = windows.only(where: { $0.windowIdentifier == id }), primary.isOnscreen,
      primary.processIdentifier == source.processIdentifier, primary.frame.isUsable else { return nil }
    owner = bundle
    pid = source.processIdentifier
    window = id
    // A temporary system extra can share its process with persistent controls.
    // Keep the original IDs so reuse on a row without AX cannot look like an exit.
    let owned = windows.filter { $0.processIdentifier == source.processIdentifier }
    originalIDs = bundle.hasPrefix("com.apple.") ? Set(owned.map(\.windowIdentifier)) : [id]
    guard bundle.hasPrefix("com.apple."), let row = primary.menuBarRow,
      row.isUsable, row.contains(boundary) else { visiblePeers = []; return }
    let sources = items.filter { $0.observation.processIdentifier == source.processIdentifier
      || $0.observation.bundleIdentifier == bundle }
    let copies = Self.matchingRows(of: owned, on: row, sources: sources)
    visiblePeers = owned.compactMap { peer in
      guard peer.windowIdentifier != id, peer.menuBarRow == row, row.contains(peer.frame),
        safeFrame.contains(peer.frame), NativeMenuBarController.hiddenSide(peer.frame, boundary: boundary) == false,
        let item = Self.protectedPeer(peer, owner: bundle, items: items) else { return nil }
      let identifier = item.observation.metadata.identifierCandidate
      let named = identifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      return Peer(primary: peer, identifier: identifier, copies: named ? copies[peer.windowIdentifier] ?? [] : [])
    }
  }

  // At the original obstruction, require the entire process row, including
  // the blocker, to agree in width, order and distance from the right edge.
  // This only accounts for unchanged extra windows. AX must stay on the original.
  private static func matchingRows(of windows: [StatusWindowState], on row: ItemFrame,
    sources: [ClassifiedSourceItem]) -> [UInt32: Set<StatusWindowState>] {
    var rows: [ItemFrame: [StatusWindowState]] = [:]
    for window in windows {
      guard window.windowIdentifier > 0, let bar = window.measuredRow else { return [:] }
      rows[bar, default: []].append(window)
    }
    guard rows.count > 1, windows.hasUniqueWindowIDs,
      let originals = rows.removeValue(forKey: row)?.sorted(by: { $0.frame.x < $1.frame.x }) else { return [:] }
    // A second AX item on another row may be an independent sibling.
    // Require one binding per original and none on the proposed copies.
    guard sources.count == originals.count,
      Set(sources.compactMap { $0.observation.statusWindowIdentifier }) == Set(originals.map(\.windowIdentifier)),
      zip(originals, originals.dropFirst()).allSatisfy({ $0.frame.maxX <= $1.frame.x }) else { return [:] }
    var copies: [UInt32: Set<StatusWindowState>] = [:]
    for (bar, peers) in rows {
      let others = peers.sorted { $0.frame.x < $1.frame.x }
      guard others.count == originals.count else { return [:] }
      for (primary, copy) in zip(originals, others) {
        guard primary.frame.width == copy.frame.width,
          row.maxX - primary.frame.maxX == bar.maxX - copy.frame.maxX else { return [:] }
        copies[primary.windowIdentifier, default: []].insert(copy)
      }
    }
    return copies
  }

  private static func protectedPeer(_ peer: StatusWindowState, owner: String,
    items: [ClassifiedSourceItem]) -> ClassifiedSourceItem? {
    guard peer.isOnscreen, peer.frame.isUsable,
      let item = items.only(where: { $0.observation.statusWindowIdentifier == peer.windowIdentifier }),
      item.manageability == .protected, item.identity.persistentKey != nil,
      item.observation.role == "AXMenuBarItem", item.observation.isOnscreen == true,
      item.observation.processIdentifier == peer.processIdentifier, item.observation.bundleIdentifier == owner,
      let frame = item.observation.frame, frame.isUsable, peer.frame.contains(frame) else { return nil }
    if let identifier = item.observation.metadata.identifierCandidate,
      items.contains(where: { $0.observation.bundleIdentifier == owner
        && $0.observation.statusWindowIdentifier != peer.windowIdentifier
        && $0.observation.metadata.identifierCandidate == identifier }) { return nil }
    return item
  }

  func onlyKnownPeersRemain(_ windows: [StatusWindowState], sources: [ClassifiedSourceItem]) -> Bool {
    guard !sources.isEmpty else { return false }
    var known = Set<StatusWindowState>()
    var verified = 0
    for peer in visiblePeers where windows.contains(peer.primary) {
      guard let item = Self.protectedPeer(peer.primary, owner: owner, items: sources),
        item.observation.metadata.identifierCandidate == peer.identifier else { return false }
      verified += 1
      known.insert(peer.primary)
      known.formUnion(peer.copies)
    }
    return verified == sources.count && windows.allSatisfy(known.contains)
  }
}

private struct MenuBarFailure: LocalizedError {
  let errorDescription: String?
  let reason: DiagnosticHistory.Reason
  let obstacles: [ConcealmentObstacle]?
  init(_ message: String, reason: DiagnosticHistory.Reason = .unknown, obstacles: [ConcealmentObstacle]? = nil) {
    errorDescription = message
    self.reason = reason
    self.obstacles = obstacles
    nativeLog.error("failure: \(message, privacy: .public)")
  }
}

enum NativeMenuActionError: LocalizedError, Equatable {
  // AXPress can stay inside a native menu's tracking loop after delivery.
  // Callers must verify an observed menu cycle, and must never retry the press.
  case responseTimedOut
  case inputNotIdle
  case inputInterrupted
  case placementInterrupted
  case inventoryUnavailable

  var errorDescription: String? {
    switch self {
    case .responseTimedOut:
      L("The native action did not confirm a response. Check the app before trying again.")
    case .inputNotIdle:
      L("Release the mouse and keyboard, stop moving the pointer, then try again.")
    case .inputInterrupted:
      L("Physical input interrupted the action. The selected item can be restored without revealing the section.")
    case .placementInterrupted:
      L("Physical input interrupted the action. The section remains revealed.")
    case .inventoryUnavailable:
      L("A complete, fresh menu-bar inventory is unavailable. Refresh and try again.")
    }
  }
}

enum MenuBarMoves {
  case savedOrder
  case only(Set<String>)

  func allows(_ key: String) -> Bool {
    switch self {
    case .savedOrder: true
    case .only(let keys): keys.contains(key)
    }
  }
}

private struct MenuBarEnvironment: Equatable {
  let display: UInt32
  let displayWidth: Double
  let displayFrame: ItemFrame
  let safeFrame: ItemFrame
  let occlusionFrame: ItemFrame?
  let boundary: ItemFrame
  let launcher: ItemFrame
  let boundaryWindowID: UInt32
  let launcherWindowID: UInt32

  var boundaryWindow: NativeMenuBarController.StatusWindowBinding { control(boundaryWindowID) }
  var launcherWindow: NativeMenuBarController.StatusWindowBinding { control(launcherWindowID) }

  private func control(_ id: UInt32) -> NativeMenuBarController.StatusWindowBinding {
    .init(id: id, pid: ProcessInfo.processInfo.processIdentifier, bundle: Bundle.main.bundleIdentifier)
  }

  func sameDisplay(as other: Self) -> Bool {
    display == other.display && displayFrame == other.displayFrame && safeFrame == other.safeFrame
      && occlusionFrame == other.occlusionFrame
  }

  func sameControls(as other: Self) -> Bool {
    sameDisplay(as: other) && boundaryWindowID == other.boundaryWindowID
      && launcherWindowID == other.launcherWindowID && boundary.width == other.boundary.width
  }
}

private struct RestorationState: Equatable {
  let environment: MenuBarEnvironment
  let windows: [StatusWindowState]
  let selected: ItemFrame
}

private struct MenuBarEnvironmentSeed: Equatable, Sendable {
  struct Screen: Equatable, Sendable {
    let display: UInt32
    let bounds: CGRect
    let row: CGRect
    let safeFrame: ItemFrame
    let occlusionFrame: ItemFrame?
  }
  struct Control: Equatable, Sendable {
    let id: UInt32
    let appKitFrame: CGRect
  }
  let generation: Int
  let inspectionRevision: Int
  let isConcealed: Bool
  let concealedSourcePIDs: [String: Int32]
  let activeDisplay: UInt32?
  let ownPID: Int32
  let screens: [Screen]
  let controls: [Control]
  let boundaryID: UInt32?
  let launcherID: UInt32
  let boundarySize: CGSize?
  let launcherSize: CGSize

  var windowIDs: [UInt32] { controls.map(\.id) }
}

/// The separator is a real status item. Its right edge separates the two native
/// sections; growing it pushes items on its left out of the menu bar.
@MainActor
final class NativeMenuBarController: NSObject {
  private typealias GeometryRefusal = DiagnosticHistory.ControlGeometryRefusal
  private static let boundaryName = "TrayNook.HiddenBoundary"
  private let launcher: NSStatusItem
  private let metadataReader: WindowMetadataReader
  private let pointerProbe = HitReader(label: "TrayNook.PointerHitTest",
    timeout: .milliseconds(500), qos: .userInitiated, load: hitTarget)
  private enum InventoryRead: Sendable {
    case expired
    case sample(InventorySnapshot, stable: Bool)
  }
  private let actionInventory = LatestRead<ContinuousClock.Instant, InventoryRead>(
    label: "TrayNook.ActionInventory", timeout: .seconds(3), qos: .userInitiated
  ) { deadline in
    guard let budget = scanBudget(until: deadline) else { return .expired }
    let snapshot = AccessibilityInventoryScanner(scanBudgetSeconds: budget).scan(promptForPermission: false)
    // Both visible placeholders and concealed owners without AX items need
    // a second, identical sample of every source window, including mirrors.
    let stable = snapshot.timedOutOwners == nil
      || AccessibilityInventoryScanner.sourceStatusSnapshot() == snapshot.statusWindows
    return .sample(snapshot, stable: stable)
  }
  private let boundaryPosition = BoundaryPositionRollback()
  private var separator: NSStatusItem?
  // Two points keep the drag target and safety edge usable without an empty icon slot.
  private let compactWidth: CGFloat = 2
  private var generation = 0
  private var pendingRelease: CGEvent?
  // A cancelled drag can already have released its button by the time the
  // caller sees the error. Remember the posting boundary across cleanup.
  private(set) var targetedDragRevision: UInt64 = 0
  /// Persistent identity key → process trusted to own that concealed item.
  private(set) var concealedSourcePIDs: [String: Int32] = [:]
  private var cursorHidden = false
  private(set) var isConcealed = false
  /// The AX menu-bar row follows the display that holds the active app's key
  /// window, so geometry is computed for the display of the latest inventory.
  private var activeDisplay: CGDirectDisplayID?
  private var inspectionRevision = 0
  private(set) var isBusy = false {
    didSet {
      if isBusy && !oldValue {
        inspectionRevision += 1
        metadataReader.cancelAll()
      }
    }
  }
  var onReveal: (() -> Void)?
  var onSessionSuspend: ((String) -> Void)?
  var onExternalReveal: (() -> Void)?
  var onMenuBarRowChange: (() -> Void)?

  struct ItemInspection: Equatable {
    let behindBoundary: Bool?
    let isClipped: Bool
    let isVerifiedVisible: Bool
  }

  struct Inspection: Equatable {
    let setupMessage: String?
    let items: [String: ItemInspection]
    var menuBarOrder: PreviewMenuBarOrder? = nil
    var expandedBoundary: ItemFrame? = nil
    var launcherObstructed = false
  }

  struct PreviewMenuBarOrder: Equatable {
    let beforeLauncher: [String]
    let afterLauncher: [String]

    var keys: [String] { beforeLauncher + afterLauncher }

    func launcherIndex(in keys: [String]) -> Int {
      let trailing = Set(afterLauncher)
      return keys.firstIndex { trailing.contains($0) } ?? keys.endIndex
    }
  }

  var hasVisibleBoundary: Bool { separator?.isVisible == true }
  var needsRevealCleanup: Bool {
    isConcealed || hasVisibleBoundary || isBusy || hasPendingActivation || pendingRelease != nil || cursorHidden
  }

  /// Polling and presentation share one geometry read; native actions still query afresh.
  func inspect(_ items: [ClassifiedSourceItem], proposing owners: [String: Int32] = [:]) -> Inspection {
    guard let seed = environmentSeed() else { return inspect(items, in: nil) }
    return inspect(items, seed: seed, windows: WindowMetadata.read(ids: seed.windowIDs), proposing: owners)
  }

  /// Observational reads may wait off-main; input actions never consume this result.
  func inspectLatest(_ items: [ClassifiedSourceItem], proposing owners: [String: Int32] = [:]) async
    -> Result<Inspection, DiagnosticHistory.NativeInspectionFailure> {
    guard !isBusy, !Task.isCancelled else { return .failure(.init(.operationState)) }
    guard let seed = environmentSeed() else { return .success(inspect(items, in: nil)) }
    let commandDrag = seed.isConcealed && CGEventSource.buttonState(.hidSystemState, button: .left)
      && CGEventSource.flagsState(.hidSystemState).contains(.maskCommand)
    let sourceIDs = items.compactMap(\.observation.statusWindowIdentifier)
    let requestedIDs = Array(Set(seed.windowIDs + sourceIDs)).sorted()
    let windows = await metadataReader.read(requestedIDs)
    guard !Task.isCancelled, !isBusy else { return .failure(.init(.operationState)) }
    guard environmentSeed() == seed else { return .failure(.init(.environmentChanged)) }
    if let windows {
      if let refusal = Self.windowBindingRefusal(of: items, in: windows) {
        return seed.boundaryID == nil ? .success(inspect(items, in: nil)) : .failure(refusal)
      }
      return .success(inspect(items, seed: seed, windows: windows, proposing: owners, commandDrag: commandDrag))
    }
    return seed.boundaryID == nil ? .success(inspect(items, in: nil)) : .failure(.init(.metadataUnavailable))
  }

  private func inspect(_ items: [ClassifiedSourceItem], seed: MenuBarEnvironmentSeed,
    windows: [WindowMetadata], proposing owners: [String: Int32], commandDrag: Bool = false) -> Inspection {
    let controls = controlWindows(seed: seed, metadata: windows)
    let environment = environment(seed: seed, controls: controls)
    var inspection = inspect(items, in: environment, proposing: owners, commandDrag: commandDrag)
    if !seed.isConcealed, separator?.isVisible == false {
      inspection.launcherObstructed = Self.launcherObstructed(id: seed.launcherID, ownPID: seed.ownPID,
        metadata: windows, activeDisplay: seed.activeDisplay, menuBarRows: seed.screens.map { ($0.display, $0.row) },
        savedPosition: Self.launcherPosition)
    }
    // The preview still works before the separator has been created.
    if let row = environment.map({ ($0.launcher, $0.safeFrame) })
      ?? launcherInRow(seed: seed, controls: controls).map({ ($0.button, $0.safeFrame) }) {
      inspection.menuBarOrder = Self.previewMenuBarOrder(items, launcher: row.0, safeFrame: row.1)
    }
    return inspection
  }

  static func previewMenuBarOrder(_ items: [ClassifiedSourceItem], launcher: ItemFrame,
    safeFrame: ItemFrame) -> PreviewMenuBarOrder? {
    guard safeFrame.contains(launcher), launcher.isUsable else { return nil }
    let visible = items.compactMap { item -> (key: String, x: Double)? in
      guard let key = item.identity.persistentKey, item.observation.isOnscreen == true,
        let frame = item.observation.frame, visibleSideIsSafe(frame, safeFrame: safeFrame),
        frame.y < launcher.maxY, frame.maxY > launcher.y else { return nil }
      return (key, frame.midX)
    }.sorted { $0.x == $1.x ? $0.key < $1.key : $0.x < $1.x }
    return PreviewMenuBarOrder(beforeLauncher: visible.filter { $0.x < launcher.midX }.map(\.key),
      afterLauncher: visible.filter { $0.x >= launcher.midX }.map(\.key))
  }

  static func windowBindingRefusal(of items: [ClassifiedSourceItem], in windows: [WindowMetadata])
    -> DiagnosticHistory.NativeInspectionFailure? {
    // Distinguish a missing ID from a duplicate without allocating an array per window.
    let byID = Dictionary(windows.lazy.map { ($0.id, Optional($0)) }, uniquingKeysWith: { _, _ in nil })
    for item in items {
      let observation = item.observation
      guard let id = observation.statusWindowIdentifier else { continue }
      guard let match = byID[id] else { return .init(.windowMissing) }
      guard let window = match else { return .init(.windowAmbiguous) }
      // The scanner and the targeted read both get source visibility from WindowServer.
      guard window.pid == observation.processIdentifier else { return .init(.ownerChanged) }
      if let visible = observation.isOnscreen, visible != window.isVisible {
        return .init(visibilityChange: window.isVisible ? .becameOnscreen : .becameOffscreen,
          bundleIdentifier: observation.bundleIdentifier)
      }
    }
    return nil
  }

  private func inspect(_ items: [ClassifiedSourceItem], in environment: MenuBarEnvironment?,
    proposing owners: [String: Int32] = [:], commandDrag: Bool = false) -> Inspection {
    let inspectItem = placementInspector(in: environment, proposing: owners, commandDrag: commandDrag)
    var inspected = [String: ItemInspection](minimumCapacity: items.count)
    for item in items { inspected[item.observation.runtimeID] = inspectItem(item) }
    let message = setupMessage(in: environment)
    return Inspection(setupMessage: message, items: inspected,
      expandedBoundary: isConcealed && message == nil ? environment?.boundary : nil)
  }

  func placementState(of item: ClassifiedSourceItem) -> ItemInspection {
    placementInspector(in: environment())(item)
  }

  /// Resolve the display and the controls once for the row, including when
  /// there is no separator. A native action always creates a fresh inspector.
  private func placementInspector(in environment: MenuBarEnvironment?,
    proposing owners: [String: Int32] = [:], commandDrag: Bool = false) -> (ClassifiedSourceItem) -> ItemInspection {
    let clipped = clippingTest(in: environment)
    let concealed = isConcealed
    let hasDivider = concealed || hasVisibleBoundary
    guard let environment, Self.launcherIsSafe(environment.launcher, boundary: environment.boundary,
      safeFrame: environment.safeFrame, expanded: concealed) else {
      return { ItemInspection(behindBoundary: hasDivider ? nil : false,
        isClipped: clipped($0.observation), isVerifiedVisible: false) }
    }
    let pids = concealedSourcePIDs
    return { item in
      let source = item.observation
      let isClipped = clipped(source)
      let owner = item.identity.persistentKey.flatMap { owners[$0] ?? pids[$0] }
      let behind = Self.boundarySide(of: source, in: environment, concealed: concealed,
        owned: owner == source.processIdentifier, clipped: isClipped, commandDrag: commandDrag)
      let visible = !isClipped && Self.visibleOnRow(source, boundary: environment.boundary, safeFrame: environment.safeFrame)
      return ItemInspection(behindBoundary: hasDivider ? behind : false,
        isClipped: isClipped, isVerifiedVisible: visible)
    }
  }

  /// Status-item reordering needs the real pointer path, so the pointer does
  /// jump during a move. Hiding it makes the jump invisible; the pointer is
  /// warped back and shown again as soon as the synthesized input is done.
  private func hideCursor() {
    guard !cursorHidden else { return }
    // Unverified on device: WindowServer may ignore this for a process that
    // is not frontmost even though the call reports success. The dropdown
    // regression's cursor witness is the check; see Tests/Manual/DropdownUIRegression.swift.
    cursorHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success
  }

  private func showCursor() {
    guard cursorHidden else { return }
    cursorHidden = false
    CGDisplayShowCursor(CGMainDisplayID())
  }

  init(launcher: NSStatusItem, metadataReader: WindowMetadataReader = WindowMetadataReader()) {
    self.launcher = launcher
    self.metadataReader = metadataReader
    super.init()
    let smokeTest = CommandLine.arguments.contains("--smoke-test")
    if !smokeTest {
      Self.restorePosition(of: launcher, name: "TrayNookLauncher", fallback: 0)
    }
    let separator = NSStatusBar.system.statusItem(withLength: compactWidth)
    separator.isVisible = false
    if !smokeTest {
      Self.restorePosition(of: separator, name: Self.boundaryName, fallback: initialBoundaryPosition,
        visible: false)
    }
    // Allocate the boundary's native slot only while arranging or concealing items.
    separator.button?.setAccessibilityLabel(L("TrayNook hidden section separator"))
    separator.button?.target = self
    separator.button?.action = #selector(separatorClicked)
    self.separator = separator
    NotificationCenter.default.addObserver(
      self, selector: #selector(environmentChanged),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(environmentChanged), name: name, object: nil)
    }
  }

  var setupMessage: String? {
    setupMessage(in: environment())
  }

  private func setupMessage(in environment: MenuBarEnvironment?) -> String? {
    guard separator?.isVisible == true else { return nil }
    if let environment {
      let edge = ItemFrame(x: environment.boundary.maxX - 2, y: environment.boundary.y,
        width: 2, height: environment.boundary.height)
      if !environment.safeFrame.contains(environment.launcher) || !environment.safeFrame.contains(edge) {
        return L("There is not enough visible menu-bar space for TrayNook's controls. Temporarily quit a menu-bar app to free space, then choose Apply Saved Layout.")
      }
    }
    guard let environment,
      Self.launcherIsSafe(environment.launcher, boundary: environment.boundary,
        safeFrame: environment.safeFrame, expanded: isConcealed)
    else {
      return L("Choose Apply Saved Layout to position TrayNook's controls automatically. Keep the tray icon on the visible right side of the menu bar.")
    }
    return nil
  }

  func reveal(keepBoundaryVisible: Bool = false) {
    nativeLog.notice("reveal (was concealed: \(self.isConcealed))")
    if let pendingActivation {
      DiagnosticHistory.shared.record(.selectedReturn, outcome: .cancelled,
        bundleIdentifier: pendingActivation.source.observation.bundleIdentifier,
        operationID: pendingActivation.operationID)
    }
    cancelNativeInput()
    separator?.length = compactWidth
    if let separator { Self.setVisiblePreservingPosition(separator, visible: keepBoundaryVisible) }
    isConcealed = false
    concealedSourcePIDs.removeAll()
    pendingActivation = nil
    onReveal?()
  }

  private func cancelNativeInput() {
    generation += 1
    actionInventory.cancelAll()
    pointerProbe.cancelAll()
    metadataReader.cancelAll()
    releasePointer()
    showCursor()
  }

  func screenParametersChanged() {
    DiagnosticHistory.shared.record(.display, outcome: .changed)
    cancelNativeInput()
    activeDisplay = nil
    guard isConcealed, let separator else { return }
    let widths = Self.displayBounds.map(\.width)
    // Keep the expanded length while mirrors are recreated, including on removal.
    separator.length = Self.concealmentLength(current: separator.length, displayWidths: widths)
  }

  static func concealmentLength(current: CGFloat, displayWidths: [CGFloat]) -> CGFloat {
    max(current, (displayWidths.filter { $0.isFinite && $0 > 0 }.max() ?? 0) + 2)
  }

  /// Force AppKit to lay out all copies again without collapsing the hidden
  /// section or dragging an item on a display AX cannot currently address.
  func refreshConcealedMirrors() -> Bool {
    guard isConcealed, !isBusy, !hasPendingActivation, let separator else { return false }
    let widths = Self.displayBounds.map(\.width)
    guard !widths.isEmpty else { return false }
    let minimum = Self.concealmentLength(current: 0, displayWidths: widths)
    separator.length = separator.length > minimum ? max(minimum, separator.length - 1) : minimum + 1
    nativeLog.notice("Refreshed the divider for visible copies of hidden items on another display")
    return true
  }

  /// Packaged smoke uses only our controls and synthetic bindings, never native input.
  func verifyDisplayChangeBehavior(afterScreenChange: () -> Bool = { true }) -> Bool {
    guard !isBusy, !isConcealed, pendingActivation == nil, let separator else { return false }
    let previousLength = separator.length
    let previousVisibility = separator.isVisible
    let previousDisplay = activeDisplay
    let previousOwners = concealedSourcePIDs
    let previousOnReveal = onReveal
    defer {
      isBusy = false
      isConcealed = false
      pendingActivation = nil
      concealedSourcePIDs = previousOwners
      activeDisplay = previousDisplay
      separator.length = previousLength
      Self.setVisiblePreservingPosition(separator, visible: previousVisibility)
      onReveal = previousOnReveal
    }
    let pid = ProcessInfo.processInfo.processIdentifier
    let source = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "display-change-fixture",
      processIdentifier: pid, bundleIdentifier: "example.display-change", applicationName: "Display fixture",
      role: kAXMenuBarItemRole as String, frame: ItemFrame(x: 0, y: 0, width: 24, height: 24),
      actions: [kAXPressAction as String], metadata: LiveAccessibilityMetadata(), observedOrder: 0)])[0]
    let binding = StatusWindowBinding(id: 1, pid: pid, bundle: source.observation.bundleIdentifier)
    pendingActivation = PendingActivation(source: source, sourceWindow: binding, returnWindow: binding,
      originalGap: 0, alternateReturn: nil)
    concealedSourcePIDs = ["example.display-change": pid]
    separator.length = 6000
    Self.setVisiblePreservingPosition(separator, visible: true)
    isConcealed = true
    isBusy = true
    var revealed = false
    onReveal = { revealed = true }
    let token = generation
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    let preserved = afterScreenChange() && !revealed && isConcealed && separator.isVisible && separator.length >= 6000
      && concealedSourcePIDs == ["example.display-change": pid] && pendingActivation?.sourceWindow == binding
      && pendingActivation?.returnWindow == binding && pendingActivation?.source == source
    do { try checkOperation(token); return false }
    catch { return preserved && (error as? NativeMenuActionError) == .inventoryUnavailable }
  }

  /// A concealed source restarted. Trust its new process for the same identity
  /// so its proxy keeps working without reopening the whole section.
  func adoptProcess(key: String, pid: Int32) {
    guard isConcealed else { return }
    concealedSourcePIDs[key] = pid
  }

  func remove() {
    reveal()
    metadataReader.shutdown()
    actionInventory.shutdown()
    pointerProbe.shutdown()
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    if let separator { Self.removePreservingPosition(separator) }
    separator = nil
    boundaryPosition.restore()
  }

  /// AppKit restores this position when autosave visibility is attached. Keep
  /// the undocumented defaults key isolated to our own two status items.
  private static func preferredPositionKey(_ name: String) -> String {
    "NSStatusItem Preferred Position \(name)"
  }

  private static func restorePosition(of item: NSStatusItem, name: String, fallback: Double, force: Bool = false,
    visible: Bool = true) {
    let key = preferredPositionKey(name)
    let saved = (UserDefaults.standard.object(forKey: key) as? NSNumber)?.doubleValue
    let position = !force ? saved.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? fallback : fallback
    item.isVisible = false
    UserDefaults.standard.set(position, forKey: key)
    attachPosition(of: item, name: name)
    item.isVisible = visible
    UserDefaults.standard.set(position, forKey: key)
  }

  // After hiding a compact divider, AppKit can leave the other display's
  // copy detached. It then grows to the right without pushing icons away.
  // Reattach the saved slot while hidden, before showing either copy.
  private static func attachPosition(of item: NSStatusItem, name: String) {
    if item.autosaveName == name { item.autosaveName = nil }
    item.autosaveName = name
  }

  private static func setVisiblePreservingPosition(_ item: NSStatusItem, visible: Bool) {
    guard item.isVisible != visible else { return }
    guard let name = item.autosaveName else { item.isVisible = visible; return }
    let key = preferredPositionKey(name)
    let position = UserDefaults.standard.object(forKey: key)
    if visible { attachPosition(of: item, name: name) }
    item.isVisible = visible
    if let position { UserDefaults.standard.set(position, forKey: key) }
  }

  static func removePreservingPosition(_ item: NSStatusItem) {
    guard let name = item.autosaveName else {
      NSStatusBar.system.removeStatusItem(item)
      return
    }
    let key = preferredPositionKey(name)
    let position = UserDefaults.standard.object(forKey: key)
    NSStatusBar.system.removeStatusItem(item)
    if let position { UserDefaults.standard.set(position, forKey: key) }
  }

  private var initialBoundaryPosition: Double {
    let screen = launcher.button?.window?.screen ?? NSScreen.main
    let width = screen?.auxiliaryTopRightArea?.width ?? screen?.frame.width ?? 800
    return min(600, max(1, width - 64))
  }

  static func nextBoundaryPosition(from position: Double, shortfall: Double, clippedAt: Double?) -> Double? {
    if let clippedAt {
      guard clippedAt - position > 1 else { return nil }
      return (position + clippedAt) / 2
    }
    // macOS rounds preferred positions to native slots. Account for the measured
    // gap as well as slot rounding when the last request fell short.
    return position + max(24, shortfall + 8)
  }

  static func launcherVisibility(id: UInt32, ownPID: Int32, metadata: [WindowMetadata]) -> Bool? {
    guard id != 0, metadata.count == 1, let window = metadata.first, window.id == id, window.pid == ownPID else {
      return nil
    }
    return window.isVisible
  }

  private static var launcherPosition: Double? {
    (UserDefaults.standard.object(forKey: preferredPositionKey("TrayNookLauncher")) as? NSNumber)?.doubleValue
  }

  /// Reuse the poll's targeted read. A clipped home window on an inactive
  /// display must not hold up a usable mirror. Only preparation can reset a slot.
  static func launcherObstructed(id: UInt32, ownPID: Int32, metadata: [WindowMetadata], activeDisplay: UInt32?,
    menuBarRows: [(display: UInt32, frame: CGRect)], savedPosition: @autoclosure () -> Double?) -> Bool {
    let home = metadata.filter { $0.id == id }
    guard launcherVisibility(id: id, ownPID: ownPID, metadata: home) == false,
      let window = home.first, let display = controlDisplay(for: window.frame, menuBarRows: menuBarRows),
      display == activeDisplay || (activeDisplay == nil && menuBarRows.count == 1) else { return false }
    return !shouldResetLauncher(isVisible: false, savedPosition: savedPosition(),
      displayWidths: menuBarRows.map(\.frame.width))
  }

  static func shouldResetLauncher(isVisible: Bool?, savedPosition: Double?, displayWidths: [CGFloat]) -> Bool {
    guard isVisible == false, let savedPosition, savedPosition.isFinite,
      let widestDisplay = displayWidths.filter({ $0.isFinite && $0 > 0 }).max() else { return false }
    // Crowding or an inactive display can temporarily hide a valid launcher slot.
    return savedPosition > widestDisplay
  }

  @MainActor
  final class BoundaryPositionRollback {
    private let defaults: UserDefaults
    private var restorePosition: (() -> Void)?

    init(in defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func preserve() {
      let key = preferredPositionKey(boundaryName)
      let original = defaults.object(forKey: key)
      restorePosition = { [defaults] in
        if let original { defaults.set(original, forKey: key) }
        else { defaults.removeObject(forKey: key) }
      }
    }

    func restore() {
      let restore = restorePosition
      restorePosition = nil
      restore?()
    }

    func prepare(cleanup: (Error) -> Void,
      _ prepare: @MainActor (_ preservePosition: () -> Void) async throws -> Void) async throws {
      do {
        try await prepare(preserve)
        restorePosition = nil
      } catch {
        cleanup(error)
        // Hiding the separator can also write its preference.
        restore()
        throw error
      }
    }
  }

  /// AppKit can put the separator one slot too far left. If the next
  /// items already belong together, move our divider past that run.
  static func adjacentHiddenRun(in items: [ClassifiedSourceItem], hiddenKeys: Set<String>,
    boundary: ItemFrame, launcher: ItemFrame, safeFrame: ItemFrame)
    -> (count: Int, anchor: RawSourceItemObservation?)? {
    guard !hiddenKeys.isEmpty else { return nil }
    let candidates = items.filter { item in
      guard let frame = item.observation.frame else { return false }
      return frame.minX < launcher.minX && hiddenSide(frame, boundary: boundary) == false
    }.sorted { $0.observation.frame!.minX < $1.observation.frame!.minX }
    var count = 0
    for item in candidates {
      let source = item.observation
      guard source.isOnscreen == true, let frame = source.frame, safeFrame.contains(frame) else { return nil }
      guard mayHide(item, allowedKeys: hiddenKeys) else {
        return count == 0 ? nil : (count, source)
      }
      count += 1
    }
    return count == 0 ? nil : (count, nil)
  }

  /// Establish our controls without asking the user to drag an offscreen item.
  /// Preserve the launcher slot while looking for a safe place for the separator.
  func prepareLayout(keepingVisible: Set<String> = [], fixedVisible: Set<String> = [],
    hiddenKeys: Set<String> = [],
    inventoryRefused: (DiagnosticHistory.SavedLayoutFailure) -> Void = { _ in }) async throws {
    guard !isBusy else { throw MenuBarFailure(L("Another menu-bar action is in progress.")) }
    isBusy = true
    var token = generation
    var didReveal = false
    var refusal = DiagnosticHistory.SavedLayoutRefusal.controlPlacement
    var compactRefusal: GeometryRefusal?
    var launcherVisibleWithoutSeparator: Bool?
    defer { isBusy = false }
    try await boundaryPosition.prepare(cleanup: { error in
      if (token == generation || !isConcealed),
        didReveal || !isConcealed || (error as? NativeMenuActionError) != .inputNotIdle { reveal() }
      if (error as? NativeMenuActionError) == .inventoryUnavailable {
        var geometry = refusal == .compactControlGeometry ? compactRefusal : nil
        if geometry?.check == .homeOffscreen, geometry?.control == .launcher {
          geometry?.launcherVisibleWithoutSeparator = launcherVisibleWithoutSeparator
        }
        var detail = refusal.rawValue
        if let geometry {
          detail += " \(geometry.control?.rawValue ?? "display").\(geometry.check.rawValue)"
        }
        nativeLog.notice("prepare layout inventory refused: \(detail, privacy: .public)")
        inventoryRefused(.init(refusal, controlGeometry: geometry))
      }
    }) { preservePosition in
      try await waitForIdleInput(token: token, checkingKeys: false)
      try checkOperation(token)
      preservePosition()
      reveal(keepBoundaryVisible: true)
      didReveal = true
      token = generation
      try await pause(0.25, token: token)
      guard let separator else {
        refusal = .compactControlGeometry
        compactRefusal = .init(check: .appKitWindowUnavailable, control: .separator)
        throw NativeMenuActionError.inventoryUnavailable
      }
      // Share one replacement read across all separator position attempts.
      var rechecked = false
      @MainActor func scan(_ stage: DiagnosticHistory.SavedLayoutRefusal) async throws -> InventorySnapshot {
        refusal = stage
        let snapshot = try await freshInventory(token: token, recheck: rechecked ? nil : .layout(stage),
          onRecheck: { rechecked = true })
        refusal = .controlPlacement
        // Accepting the scan can switch menu-bar rows and invalidate this operation.
        try checkOperation(token)
        return snapshot
      }
      var snapshot = try await scan(.initialNativeInventory)
      let boundaryName = Self.boundaryName
      @MainActor func positionBoundary(_ position: Double) async throws {
        try requireIdleInput(checkingKeys: false)
        Self.restorePosition(of: separator, name: boundaryName, fallback: position, force: true)
        try await pause(0.25, token: token)
      }
      @MainActor func compactEnvironment() -> MenuBarEnvironment? {
        compactRefusal = nil
        guard let current = environment(reportRefusal: { compactRefusal = $0 }) else { return nil }
        guard current.safeFrame.contains(current.boundary) else {
          compactRefusal = .init(check: .outsideSafeArea, control: .separator)
          return nil
        }
        guard current.safeFrame.contains(current.launcher) else {
          compactRefusal = .init(check: .outsideSafeArea, control: .launcher)
          return nil
        }
        return current
      }
      var position = (UserDefaults.standard.object(forKey: Self.preferredPositionKey(boundaryName)) as? NSNumber)?
        .doubleValue ?? initialBoundaryPosition
      if compactEnvironment() == nil {
        // A stale separator slot can clip either control. Test the launcher on
        // its own before repairing an out-of-range saved position.
        Self.setVisiblePreservingPosition(separator, visible: false)
        try await pause(0.25, token: token)
        let launcherName = "TrayNookLauncher"
        if let window = launcher.button?.window, let id = UInt32(exactly: window.windowNumber) {
          launcherVisibleWithoutSeparator = Self.launcherVisibility(id: id,
            ownPID: ProcessInfo.processInfo.processIdentifier, metadata: WindowMetadata.read(ids: [id]))
        }
        if Self.shouldResetLauncher(isVisible: launcherVisibleWithoutSeparator,
          savedPosition: Self.launcherPosition, displayWidths: NSScreen.screens.map(\.frame.width)) {
          try requireIdleInput(checkingKeys: false)
          nativeLog.notice("prepareLayout resetting an out-of-range launcher position")
          Self.restorePosition(of: launcher, name: launcherName, fallback: 0, force: true)
        }
        position = 0
        try await positionBoundary(position)
        snapshot = try await scan(.fallbackNativeInventory)
      }
      var clippedAt: Double?
      var lastMeasured: (position: Double, shortfall: Double)?
      var usableBeforePreferredMove: Double?
      var blocking: [String] = []
      var previousBoundaryEdge: Double?
      var unchangedRequests = 0
      var triedNativePlacement = false
      var adjustedHiddenRun = false
      for attempt in 0..<8 {
        if let current = compactEnvironment() {
          var firstRequired = current.launcher.minX
          var firstPreferred = firstRequired
          var firstRequiredSource: RawSourceItemObservation?
          blocking = []
          for item in snapshot.items {
            let source = item.observation
            guard source.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              source.isOnscreen != false, let frame = source.frame,
              Self.visibleSideIsSafe(frame, safeFrame: current.safeFrame),
              frame.minX < current.boundary.maxX - 1 else { continue }
            // For an automatic resume, move our separator or fail visible.
            // Never fall back to dragging a fixed source across the divider.
            if item.manageability == .protected || item.identity.persistentKey == nil
              || fixedVisible.contains(item.identity.persistentKey ?? "") {
              if frame.minX < firstRequired {
                firstRequired = frame.minX
                firstRequiredSource = source
              }
              blocking.append(source.applicationName ?? source.bundleIdentifier ?? "?")
            } else if attempt == 0, keepingVisible.contains(item.identity.persistentKey ?? "") {
              firstPreferred = min(firstPreferred, frame.minX)
            }
          }
          let requiredFits = blocking.isEmpty && Self.launcherIsSafe(current.launcher,
            boundary: current.boundary, safeFrame: current.safeFrame, expanded: false)
          let target = min(firstRequired, firstPreferred)
          let alignHiddenRun: Bool
          if requiredFits && target >= current.boundary.maxX - 1 {
            guard let run = Self.adjacentHiddenRun(in: snapshot.items, hiddenKeys: hiddenKeys,
              boundary: current.boundary, launcher: current.launcher, safeFrame: current.safeFrame) else { return }
            guard !adjustedHiddenRun else { throw NativeMenuActionError.inventoryUnavailable }
            adjustedHiddenRun = true
            alignHiddenRun = true
            firstRequiredSource = run.anchor
            nativeLog.notice("aligning separator past \(run.count) already grouped hidden items")
          } else { alignHiddenRun = false }
          if requiredFits { usableBeforePreferredMove = position }
          unchangedRequests = previousBoundaryEdge == current.boundary.maxX ? unchangedRequests + 1 : 0
          previousBoundaryEdge = current.boundary.maxX
          if alignHiddenRun || (!requiredFits && unchangedRequests >= 2 && !triedNativePlacement) {
            triedNativePlacement = true
            let control = current.boundaryWindow
            // AppKit can clamp preferred positions at the edge of its slots.
            // Command-drag only our separator, using the fixed item as an anchor.
            try await waitForIdleInput(token: token)
            guard environment() == current,
              !alignHiddenRun || (snapshot.statusWindows != nil
                && snapshot.statusWindows == AccessibilityInventoryScanner.sourceStatusSnapshot())
            else { throw NativeMenuActionError.inventoryUnavailable }
            let anchor = try firstRequiredSource.map { try statusWindow(for: $0, requiringOnscreen: true) }
              ?? current.launcherWindow
            try await moveTargeted(source: control, anchor: anchor, fallback: control, token: token)
            try await pause(0.25, token: token)
            snapshot = try await scan(.repositionedNativeInventory)
            continue
          }
          lastMeasured = (position, current.boundary.maxX - target)
          nativeLog.notice("prepareLayout position=\(position) boundary=\(current.boundary.maxX) target=\(target) blocking=\(blocking.count)")
        } else {
          clippedAt = position
        }
        guard attempt < 7, let lastMeasured,
          let next = Self.nextBoundaryPosition(from: lastMeasured.position,
            shortfall: lastMeasured.shortfall, clippedAt: clippedAt) else { break }
        // If only an optional move clipped, return to the known usable slot.
        position = clippedAt == nil ? next : usableBeforePreferredMove ?? next
        try await positionBoundary(position)
        snapshot = try await scan(.repositionedNativeInventory)
      }
      if !blocking.isEmpty {
        let names = Set(blocking).sorted().joined(separator: ", ")
        throw MenuBarFailure(String(format: L("macOS could not keep %@ visible. Command-drag these items to the right of TrayNook's tray icon, then choose Apply Saved Layout."), names), reason: .controlPlacementRefused)
      }
      if let current = environment(reportRefusal: {
        // Prefer the compact sample that stopped placement over this final reread.
        if compactRefusal == nil { compactRefusal = $0 }
      }) {
        if let message = setupMessage(in: current) {
          throw MenuBarFailure(message, reason: .unsafeControlGeometry)
        }
      }
      refusal = .compactControlGeometry
      throw NativeMenuActionError.inventoryUnavailable
    }
  }

  /// nil means the item cannot safely be attributed to this menu-bar row.
  func isBehindBoundary(_ classified: ClassifiedSourceItem) -> Bool? {
    placementState(of: classified).behindBoundary
  }

  private static func boundarySide(of item: RawSourceItemObservation, in environment: MenuBarEnvironment,
    concealed: Bool, owned: Bool, clipped: Bool, commandDrag: Bool) -> Bool? {
    guard let frame = item.frame else { return nil }
    if clipped {
      if owned { return true }
      if item.isOnscreen == false || environment.occlusionFrame?.contains(frame) == true { return false }
      // A partially covered, uncached source may still be visible.
    }
    if outsideDisplay(frame, display: environment.displayFrame) { return owned }
    guard let behind = observedHiddenSide(of: item, boundary: environment.boundary,
      safeFrame: environment.safeFrame, commandDrag: commandDrag) else { return nil }
    if !behind { return false }
    return (concealed ? owned : environment.safeFrame.contains(frame)) ? true : nil
  }

  static func observedHiddenSide(of item: RawSourceItemObservation, boundary: ItemFrame,
    safeFrame: ItemFrame, commandDrag: Bool) -> Bool? {
    guard let frame = item.frame, let behind = hiddenSide(frame, boundary: boundary) else { return nil }
    if behind || visibleSideIsSafe(frame, safeFrame: safeFrame) { return behind }
    // macOS lifts the dragged item out of the row. Polling can still tell which
    // side it occupies while it overlaps the row, without making it a click target.
    guard commandDrag, item.role == "AXMenuBarItem", item.isOnscreen == true,
      item.statusWindowIdentifier != nil, safeFrame.isUsable, frame.height <= safeFrame.height,
      frame.minX >= safeFrame.minX, frame.maxX <= safeFrame.maxX else { return nil }
    return false
  }

  /// True only when the item is fully inside the safe status area, on the
  /// visible side of the boundary, onscreen, and not clipped. "Not behind the
  /// boundary" is weaker: an untrusted offscreen item is also not behind it.
  func isVerifiedVisible(_ classified: ClassifiedSourceItem) -> Bool {
    placementState(of: classified).isVerifiedVisible
  }

  static func isVerifiedVisible(_ item: RawSourceItemObservation, boundary: ItemFrame,
    safeFrame: ItemFrame, displayFrame: ItemFrame, occlusionFrame: ItemFrame? = nil) -> Bool {
    !isClipped(item, boundary: boundary, displayFrame: displayFrame, occlusionFrame: occlusionFrame)
      && visibleOnRow(item, boundary: boundary, safeFrame: safeFrame)
  }

  private static func visibleOnRow(_ item: RawSourceItemObservation, boundary: ItemFrame, safeFrame: ItemFrame) -> Bool {
    guard let frame = item.frame, item.isOnscreen != false else { return false }
    return safeFrame.contains(frame) && hiddenSide(frame, boundary: boundary) == false
  }

  /// Reports sources whose pointer target is clipped by WindowServer or the
  /// camera cutout. Partial cutout overlap still needs assignment validation.
  func isClipped(_ item: RawSourceItemObservation) -> Bool {
    clippingTest(in: environment())(item)
  }

  func clippingPreventsPlacement(_ item: ClassifiedSourceItem, restoringClipped: Set<String>) -> Bool {
    let current = environment()
    guard clippingTest(in: current)(item.observation) else { return false }
    guard let current, let frame = item.observation.frame,
      Self.hiddenSide(frame, boundary: current.boundary) == true else { return true }
    return !Self.canRestoreClipped(item, keys: restoringClipped)
  }

  private static func canRestoreClipped(_ item: ClassifiedSourceItem, keys: Set<String>) -> Bool {
    guard let key = item.identity.persistentKey, key == item.observation.bundleIdentifier else { return false }
    return keys.contains(key) && item.manageability != .protected && item.observation.role == "AXMenuBarItem"
  }

  private func clippingTest(in environment: MenuBarEnvironment?) -> (RawSourceItemObservation) -> Bool {
    if let environment {
      return { Self.isClipped($0, boundary: environment.boundary, displayFrame: environment.displayFrame,
        occlusionFrame: environment.occlusionFrame) }
    }
    guard !isConcealed, separator?.isVisible == false,
      let screen = NSScreen.screens.first(where: { Self.displayID(of: $0) == activeDisplay })
        ?? launcher.button?.window?.screen,
      let display = Self.displayID(of: screen), let bounds = DisplayGeometry.bounds(of: display)
    else { return { _ in false } }
    let cutout = Self.cameraOcclusion(left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea,
      screenFrame: screen.frame, displayBounds: bounds)
    // No window target is needed to read physical clipping while the boundary is absent.
    return { item in
      guard let frame = item.frame else { return false }
      return Self.isClipped(item, boundary: frame, displayFrame: ItemFrame(bounds), occlusionFrame: cutout)
    }
  }

  @discardableResult func conceal(allowedKeys: Set<String>, restoringClipped: Set<String> = [],
    previousItems: [ClassifiedSourceItem] = [],
    onInterruptedReturns: ([ClassifiedSourceItem]) -> Void = { _ in },
    readSourceStatusWindows: () async -> [StatusWindowState]? = { AccessibilityInventoryScanner.sourceStatusSnapshot() }) async throws
    -> (baseline: [StatusWindowState]?, visibleMirrors: Set<StatusWindowBinding>) {
    guard !isBusy else { throw MenuBarFailure(L("Another menu-bar action is in progress.")) }
    isBusy = true
    reveal(keepBoundaryVisible: true)
    let token = generation
    defer { isBusy = false }
    var remaining = ArraySlice<ClassifiedSourceItem>()
    do {
      try await pause(0.25, token: token)
      try await waitForIdleInput(token: token, checkingKeys: false)
      let snapshot = try await freshInventory(token: token, recheck: .layout(.finalConcealment))
      // The window list precedes AX traversal. A moving row can make its
      // own icons look like additional protected windows. Verify both
      // positive and negative decisions against a single settled row.
      if snapshot.completeness == .complete {
        guard let windows = snapshot.statusWindows, await readSourceStatusWindows() == windows,
          snapshot.isFresh() else {
          nativeLog.notice("final concealment deferred: source windows changed or unavailable after AX scan")
          throw NativeMenuActionError.inventoryUnavailable
        }
      }
      // Accepting inventory can change the active menu-bar row and invalidate the operation.
      try checkOperation(token)
      let before = try checkedEnvironment()
      let items = snapshot.items.filter {
        $0.observation.processIdentifier != ProcessInfo.processInfo.processIdentifier
      }
      let pending = try Self.validateConcealment(items, allowedKeys: allowedKeys,
        boundary: before.boundary, safeFrame: before.safeFrame, displayFrame: before.displayFrame,
        occlusionFrame: before.occlusionFrame, statusWindows: snapshot.statusWindows,
        restoringClipped: restoringClipped, previousItems: previousItems)
      if !pending.isEmpty, snapshot.completeness != .complete { throw NativeMenuActionError.inventoryUnavailable }
      try requireIdleInput(checkingKeys: !pending.isEmpty)
      guard try checkedEnvironment() == before else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      concealedSourcePIDs = Dictionary(items.compactMap { item in
        guard Self.mayHide(item, allowedKeys: allowedKeys),
          let key = item.identity.persistentKey, let frame = item.observation.frame,
          Self.isClipped(item.observation, boundary: before.boundary, displayFrame: before.displayFrame,
            occlusionFrame: before.occlusionFrame)
            || (before.safeFrame.contains(frame) && Self.hiddenSide(frame, boundary: before.boundary) == true)
        else { return nil }
        return (key, item.observation.processIdentifier)
      }, uniquingKeysWith: { first, _ in first })
      // Hidden items must leave every menu bar, so grow to the widest display.
      let displayWidths = NSScreen.screens.compactMap { Self.displayID(of: $0) }
        .compactMap { DisplayGeometry.bounds(of: $0)?.width }
      let widestDisplay = displayWidths.max() ?? CGFloat(before.displayWidth)
      separator?.length = Self.concealmentLength(current: CGFloat(before.displayWidth) + compactWidth,
        displayWidths: displayWidths)
      nativeLog.notice("conceal allowed=\(allowedKeys.count) sources=\(self.concealedSourcePIDs.count) displayWidth=\(before.displayWidth, privacy: .public) widest=\(widestDisplay, privacy: .public) screens=\(displayWidths.description, privacy: .public) length=\(self.separator?.length ?? 0, privacy: .public)")
      isConcealed = true
      remaining = pending[...]
      try await pause(0.25, token: token)
      // Mirrored status windows can apply a length change on different run-loop turns.
      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      var afterConcealment: MenuBarEnvironment?
      var settled = false
      repeat {
        try checkOperation(token)
        afterConcealment = environment()
        if let after = afterConcealment, before.display == after.display,
          before.safeFrame == after.safeFrame,
          Self.launcherIsSafe(after.launcher, boundary: after.boundary,
            safeFrame: after.safeFrame, expanded: true),
          abs(after.launcher.x - before.launcher.x) <= 1,
          abs(after.boundary.maxX - before.boundary.maxX) <= 1 {
          settled = true
          break
        }
        try await pause(0.02, token: token)
      } while ContinuousClock.now < deadline
      guard settled else {
        nativeLog.error("conceal geometry did not settle: boundary=\(String(describing: afterConcealment?.boundary), privacy: .public) launcher=\(String(describing: afterConcealment?.launcher), privacy: .public)")
        throw NativeMenuActionError.inventoryUnavailable
      }
      // Rebind each window offscreen. Each insertion is leftmost, so work
      // right to left to preserve the sources' original relative order.
      while let item = remaining.first {
        nativeLog.notice("restoring a clipped Menu Bar item after expanding the separator")
        _ = try await showWhileConcealed(item, placement: .leftmost, returningMenuBarItem: true, token: token)
        remaining.removeFirst()
      }
      let current = await readSourceStatusWindows()
      try checkOperation(token)
      let baseline = Self.verifiedConcealmentBaseline(before: snapshot.statusWindows, after: current,
        items: items, concealedSources: concealedSourcePIDs,
        restoredOwners: Set(pending.map(\.observation.processIdentifier)))
      if !pending.isEmpty && baseline == nil { throw NativeMenuActionError.inventoryUnavailable }
      let mirrors = Self.visibleHiddenMirrors(items: items, hidden: Set(concealedSourcePIDs.keys),
        windows: current, boundary: afterConcealment?.boundary)
      return (baseline, mirrors)
    } catch {
      if token == generation || !isConcealed { reveal() }
      // A display change preserves the expanded divider. A move interrupted
      // during verification may already have landed, so recheck it too.
      else if !remaining.isEmpty { onInterruptedReturns(Array(remaining)) }
      throw error
    }
  }

  private static func onAnotherRow(_ row: ItemFrame, boundary: ItemFrame) -> Bool {
    boundary.maxX <= row.minX || boundary.maxX > row.maxX
      || boundary.y >= row.maxY || boundary.maxY <= row.y
  }

  static func isMeasuredMirror(_ copy: StatusWindowState, of primary: StatusWindowState,
    boundary: ItemFrame) -> Bool {
    guard copy.processIdentifier == primary.processIdentifier, copy.windowIdentifier > 0,
      copy.frame.width == primary.frame.width, let row = copy.measuredRow
    else { return false }
    return onAnotherRow(row, boundary: boundary)
  }

  /// AX binds the active row only. A second measured row can disprove
  /// concealment for a singleton, but cannot identify a sibling or a drag target.
  static func visibleHiddenMirrors(items: [ClassifiedSourceItem], hidden: Set<String>,
    windows: [StatusWindowState]?, boundary: ItemFrame?,
    previous: Set<StatusWindowBinding> = []) -> Set<StatusWindowBinding> {
    guard let windows, let boundary, boundary.isUsable,
      let windowsByID = windows.indexedByWindowID() else { return previous }
    // Neither a resize nor a lost row measurement disproves an existing
    // binding. A new copy still needs a measured row and matching width.
    var mirrors = previous.filter { binding in
      guard let key = binding.bundle, hidden.contains(key) else { return false }
      // On horizontally aligned displays the scanner also reports the copy
      // as a protected window. That fallback is not a new AX binding.
      for item in items where item.observation.statusWindowIdentifier == binding.id {
        guard item.observation.role == "UnverifiedStatusWindow", item.identity.persistentKey == nil,
          item.observation.processIdentifier == binding.pid, item.observation.bundleIdentifier == key
        else { return false }
      }
      guard let copy = windowsByID[binding.id], copy.processIdentifier == binding.pid, copy.isOnscreen else { return false }
      return copy.menuBarRow.map { onAnotherRow($0, boundary: boundary) } ?? true
    }
    for item in items {
      let source = item.observation
      guard mayHide(item, allowedKeys: hidden), let key = item.identity.persistentKey,
        key == source.bundleIdentifier, source.role == "AXMenuBarItem", source.processIdentifier > 0,
        let id = source.statusWindowIdentifier, id > 0,
        let primary = windowsByID[id], primary.processIdentifier == source.processIdentifier, primary.menuBarRow == nil,
        hiddenSide(primary.frame, boundary: boundary) == true else { continue }
      for copy in windows where isMeasuredMirror(copy, of: primary, boundary: boundary) {
        mirrors.insert(StatusWindowBinding(id: copy.windowIdentifier, pid: copy.processIdentifier, bundle: key))
      }
    }
    return mirrors
  }

  static func verifiedConcealmentBaseline(before: [StatusWindowState]?, after: [StatusWindowState]?,
    items: [ClassifiedSourceItem], concealedSources: [String: Int32],
    restoredOwners: Set<Int32> = []) -> [StatusWindowState]? {
    guard let before, let after, !before.isEmpty, before.count == after.count else { return nil }
    guard let previousByID = before.indexedByWindowID(), after.hasUniqueWindowIDs else { return nil }

    let concealedOwners = Set(concealedSources.values)
    var boundWindows: [UInt32: Bool] = [:]
    var boundHiddenKeys = Set<String>()
    var mixedPlacementOwners = Set<Int32>()
    for item in items where concealedOwners.contains(item.observation.processIdentifier) {
      let observation = item.observation
      let pid = observation.processIdentifier
      guard let id = observation.statusWindowIdentifier, previousByID[id]?.processIdentifier == pid
      else { return nil }
      if let key = item.identity.persistentKey, concealedSources[key] == pid {
        guard boundHiddenKeys.insert(key).inserted,
          boundWindows.updateValue(true, forKey: id) == nil else { return nil }
      } else {
        guard boundWindows.updateValue(false, forKey: id) == nil else { return nil }
        mixedPlacementOwners.insert(pid)
      }
    }
    guard boundHiddenKeys.count == concealedSources.count else { return nil }

    guard after.allSatisfy({ window in
      guard window.isValid, let previous = previousByID[window.windowIdentifier],
        previous.processIdentifier == window.processIdentifier else { return false }
      if restoredOwners.contains(window.processIdentifier) {
        guard !concealedOwners.contains(window.processIdentifier), window.isOnscreen,
          let row = window.menuBarRow, row.contains(window.frame),
          !after.contains(where: { $0.processIdentifier == window.processIdentifier
            && $0.windowIdentifier != window.windowIdentifier && $0.menuBarRow == row }) else { return false }
        return previous.menuBarRow == nil || previous.menuBarRow == row
      }
      if let hidden = boundWindows[window.windowIdentifier] {
        return hidden ? !window.isOnscreen : window.isOnscreen == previous.isOnscreen
      }
      // AX binds only the active row. An extra native window from an owner
      // with both placements cannot be assigned to either source safely.
      if concealedOwners.contains(window.processIdentifier) {
        return !window.isOnscreen
          && (!mixedPlacementOwners.contains(window.processIdentifier) || !previous.isOnscreen)
      }
      return window.isOnscreen == previous.isOnscreen
    }) else { return nil }
    return after
  }

  struct StatusWindowBinding: Hashable {
    let id: UInt32
    let pid: Int32
    let bundle: String?
  }

  /// Only copies that moved together from offscreen to distinct measured
  /// menu bars can follow a panel to another display. Never used for clicks.
  struct PromotedCopies {
    let display: UInt32
    let ids: Set<UInt32>
    let width: Double

    @MainActor init?(source: ClassifiedSourceItem, display: UInt32, before: InventorySnapshot,
      after: @autoclosure () -> [StatusWindowState]?) {
      let item = source.observation
      guard before.completeness == .complete, let bundle = item.bundleIdentifier, !bundle.hasPrefix("com.apple."),
        source.identity.persistentKey == bundle, item.role == "AXMenuBarItem", item.processIdentifier > 0,
        source.manageability != .protected, let id = item.statusWindowIdentifier,
        before.items.only(where: { $0.observation.processIdentifier == item.processIdentifier
          || $0.observation.bundleIdentifier == bundle }) == source,
        let windows = before.statusWindows, windows.hasUniqueWindowIDs else { return nil }
      let owned = windows.filter { $0.processIdentifier == item.processIdentifier }
      let ids = Set(owned.map(\.windowIdentifier))
      guard ids.count > 1, !ids.contains(0), ids.contains(id),
        let width = owned.first?.frame.width,
        owned.allSatisfy({ !$0.isOnscreen && $0.frame.isUsable && $0.frame.width == width }),
        let promoted = after() else { return nil }
      self.display = display
      self.ids = ids
      self.width = width
      guard measuredCopies(in: promoted, pid: item.processIdentifier)?.count == ids.count else { return nil }
    }

    private func measuredCopies(in windows: [StatusWindowState], pid: Int32) -> [StatusWindowState]? {
      let owned = windows.filter { $0.processIdentifier == pid }
      guard !windows.contains(where: { ids.contains($0.windowIdentifier) && $0.processIdentifier != pid }),
        windows.hasUniqueWindowIDs,
        owned.allSatisfy({ ids.contains($0.windowIdentifier) }), owned.areVisibleCopies(width: width) else { return nil }
      return owned
    }

    @MainActor func returnBinding(original: ClassifiedSourceItem, snapshot: InventorySnapshot,
      displayFrame: ItemFrame, originalDisplayConnected: Bool) -> StatusWindowBinding? {
      let pid = original.observation.processIdentifier
      let bundle = original.observation.bundleIdentifier
      guard snapshot.completeness == .complete,
        let item = snapshot.items.only(where: { $0.observation.processIdentifier == pid
          || $0.observation.bundleIdentifier == bundle }),
        NativeMenuBarController.preservesSourceIdentity(original: original, current: item),
        item.manageability != .protected, item.observation.role == "AXMenuBarItem",
        item.observation.isOnscreen == true, let frame = item.observation.frame,
        let id = item.observation.statusWindowIdentifier, id != original.observation.statusWindowIdentifier,
        let windows = snapshot.statusWindows, let copies = measuredCopies(in: windows, pid: pid),
        copies.count == ids.count || (!originalDisplayConnected && copies.count == ids.count - 1
          && !copies.contains(where: { $0.windowIdentifier == original.observation.statusWindowIdentifier })),
        let copy = copies.first(where: { $0.windowIdentifier == id }),
        let row = copy.menuBarRow, displayFrame.contains(row),
        NativeMenuBarController.selectedReturnFrameMatches(frame, window: copy.frame) else { return nil }
      return StatusWindowBinding(id: id, pid: pid, bundle: bundle)
    }
  }

  private struct PendingActivation {
    let operationID = UUID()
    let source: ClassifiedSourceItem
    var sourceWindow: StatusWindowBinding
    var returnWindow: StatusWindowBinding
    var originalGap: Double?
    var alternateReturn: (binding: StatusWindowBinding, gap: Double, hidden: Bool)?
    var promotedCopies: PromotedCopies?
    var returnObstacles: Set<UInt32> = []
    var originalReturnRow: Set<StatusWindowBinding> = []
    var hiddenPromotion: (display: UInt32, revision: UInt64)?
  }

  private var pendingActivation: PendingActivation?
  private(set) var lastSelectedReturnRefusal: DiagnosticHistory.SelectedReturnRefusal?
  private struct PendingDrag {
    let pid: Int32
    let sourceRelease: CGEvent
    let fallbackIsCurrent: (NativeMenuBarController) -> Bool
    var sessionReleasePosted = false
  }
  private var pendingDrag: PendingDrag?
  private var activeEventRelay: TargetedMenuBarEventRelay?
  var hasPendingActivation: Bool { pendingActivation != nil }
  var pendingActivationID: UUID? { pendingActivation?.operationID }
  var pendingActivationBundleIdentifier: String? { pendingActivation?.source.observation.bundleIdentifier }

  enum VisiblePlacement {
    case leftmost
    case afterClippedPeers(Set<String>)
    case before(ClassifiedSourceItem)
    case beforeLauncher
  }

  static func visiblePlacementAnchor(for placement: VisiblePlacement,
    in items: [ClassifiedSourceItem], excluding runtimeID: String,
    boundary: ItemFrame, launcher: ItemFrame, safeFrame: ItemFrame, displayFrame: ItemFrame,
    occlusionFrame: ItemFrame? = nil) throws -> ClassifiedSourceItem? {
    switch placement {
    case .leftmost:
      return leftmostVisibleSource(in: items, excluding: runtimeID, boundary: boundary,
        safeFrame: safeFrame, displayFrame: displayFrame, occlusionFrame: occlusionFrame)
    case .afterClippedPeers(let predecessors):
      // Use the fresh row, not an anchor observed before the interruption.
      // Stop at the first unrelated visible item, including protected ones.
      let candidates = items.filter { $0.identity.persistentKey.map(predecessors.contains) != true }
      let next = leftmostVisibleSource(in: candidates, excluding: runtimeID, boundary: boundary,
        safeFrame: safeFrame, displayFrame: displayFrame, occlusionFrame: occlusionFrame)
      guard let x = next?.observation.frame?.minX, x < launcher.minX else { return nil }
      return next
    case .beforeLauncher:
      return nil
    case .before(let original):
      guard let key = original.identity.persistentKey,
        let current = items.only(where: { $0.identity.persistentKey == key }),
        current.observation.runtimeID != runtimeID,
        preservesSourceIdentity(original: original, current: current),
        let window = original.observation.statusWindowIdentifier,
        current.observation.statusWindowIdentifier == window,
        isVerifiedVisible(current.observation, boundary: boundary, safeFrame: safeFrame,
          displayFrame: displayFrame, occlusionFrame: occlusionFrame) else {
        throw MenuBarFailure(L("The menu-bar items changed or are not safely visible. Refresh, then retry their order."))
      }
      return current
    }
  }

  static func leftmostVisibleSource(in items: [ClassifiedSourceItem], excluding runtimeID: String,
    boundary: ItemFrame, safeFrame: ItemFrame, displayFrame: ItemFrame,
    occlusionFrame: ItemFrame? = nil) -> ClassifiedSourceItem? {
    items.filter {
      $0.observation.runtimeID != runtimeID
        && isVerifiedVisible($0.observation, boundary: boundary, safeFrame: safeFrame,
          displayFrame: displayFrame, occlusionFrame: occlusionFrame)
    }.min {
      let left = $0.observation.frame!.minX, right = $1.observation.frame!.minX
      return left == right ? $0.observation.runtimeID < $1.observation.runtimeID : left < right
    }
  }

  static func canShowWhileConcealed(sourceWidth: Double, anchor: ItemFrame,
    boundary: ItemFrame, safeFrame: ItemFrame) -> Bool {
    sourceWidth.isFinite && sourceWidth > 0 && anchor.isUsable && boundary.isUsable && safeFrame.isUsable
      && anchor.minX - sourceWidth >= safeFrame.minX
      && boundary.maxX - sourceWidth >= safeFrame.minX + 2
  }

  private func beginConcealedPlacement() throws {
    guard !isBusy, pendingActivation == nil else {
      throw MenuBarFailure(L("Finish the current item interaction before opening another item."))
    }
    guard isConcealed else { throw NativeMenuActionError.placementInterrupted }
    isBusy = true
  }

  /// Hide only this source without collapsing the expanded boundary.
  func hideWhileConcealed(_ original: ClassifiedSourceItem, requireSingleWindow: Bool = false,
    validateInventory: (InventorySnapshot) throws -> Void = { _ in }) async throws -> ClassifiedSourceItem {
    try beginConcealedPlacement()
    defer { isBusy = false }
    let token = generation
    do {
      try await waitForIdleInput(token: token)
      let prepared = try await stableTarget(original, token: token,
        allowingClipped: true, allowingConcealed: true, validateInventory: validateInventory)
      guard prepared.item.observation.statusWindowIdentifier == original.observation.statusWindowIdentifier
        else { throw NativeMenuActionError.inventoryUnavailable }
      let before = prepared.environment
      if placementInspector(in: before)(prepared.item).behindBoundary == true { return prepared.item }
      let source = prepared.item.observation
      guard isConcealed, let key = prepared.item.identity.persistentKey,
        Self.isVerifiedVisible(source, boundary: before.boundary, safeFrame: before.safeFrame,
          displayFrame: before.displayFrame, occlusionFrame: before.occlusionFrame) else {
        throw MenuBarFailure(L("The selected item is not safely visible. Other hidden items remain hidden."))
      }
      guard try checkedEnvironment(allowingExpanded: true) == before else {
        throw MenuBarFailure(L("The menu bar changed before the action. Try again."))
      }
      let sourceWindow = try statusWindow(for: source, requiringOnscreen: true)
      let boundaryWindow = before.boundaryWindow
      try checkOperation(token)
      // Authorize the requested identity before delivery so a partial move remains recognized as hidden.
      concealedSourcePIDs[key] = source.processIdentifier
      try await moveTargeted(source: sourceWindow, anchor: boundaryWindow,
        fallback: before.launcherWindow, token: token, hiding: prepared, requireSingleWindow: requireSingleWindow)
      let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
      while ContinuousClock.now < deadline {
        let verified = try await stableTarget(prepared.item, token: token,
          allowingClipped: true, allowingConcealed: true, deadline: deadline)
        let after = verified.environment
        guard isConcealed, after.sameControls(as: before) else {
          throw MenuBarFailure(L("The item's native window changed. Other hidden items remain hidden."))
        }
        let windows = statusWindows()
        let boundaryFrame = try statusWindowFrame(boundaryWindow, in: windows)
        guard let moved = windows.first(where: { $0.binding == sourceWindow }) else {
          throw MenuBarFailure(L("The item's native window changed. Other hidden items remain hidden."))
        }
        if !moved.isOnscreen, moved.frame.maxX <= boundaryFrame.minX + 2,
          moved.frame.y < boundaryFrame.maxY, moved.frame.maxY > boundaryFrame.y,
          (try? statusWindow(for: verified.item.observation, in: windows)) == sourceWindow,
          placementInspector(in: after)(verified.item).behindBoundary == true {
          return verified.item
        }
        try await pause(0.02, token: token)
      }
      throw MenuBarFailure(L("macOS did not move this item to its saved section. Command-drag it to the right of the tray icon, then retry."))
    } catch {
      releasePointer()
      throw error
    }
  }

  private static var displayBounds: [CGRect] {
    inventoryScreens().map(\.bounds)
  }

  /// WindowServer can keep the onscreen bit set after the divider moves
  /// a window under the camera entirely beyond the left edge of the desktop.
  private static func outsideAllDisplays(_ frame: ItemFrame, displays: [CGRect]) -> Bool {
    frame.isUsable && !displays.isEmpty && displays.allSatisfy { !$0.isEmpty && !$0.intersects(frame.rect) }
  }

  /// On aligned displays the Y coordinate alone cannot identify a screen.
  /// Both frames must lie left of every screen on that row.
  private static func isOffscreenCopy(_ window: ItemFrame, axFrame: ItemFrame, displays: [CGRect]) -> Bool {
    guard let left = displays.lazy.filter({ $0.minY == window.y }).map(\.minX).min() else { return false }
    return window.maxX <= left && axFrame.maxX <= left
      && outsideAllDisplays(window, displays: displays) && outsideAllDisplays(axFrame, displays: displays)
  }

  /// Two hidden slots at the same Y can only follow a display switch if
  /// their distance from each display's right edge identifies a unique pair.
  private static func alignedCopies(_ a: ItemFrame, _ b: ItemFrame, displays: [CGRect]) -> Bool {
    let rows = displays.filter { $0.minY == a.y }.sorted { $0.minX < $1.minX }
    let (left, right) = a.x < b.x ? (a, b) : (b, a)
    return a.y == b.y && rows.count == 2 && rows[0].maxX <= rows[1].minX
      && left.maxX <= right.minX && left.width == right.width
      && rows[0].maxX - left.maxX == rows[1].maxX - right.maxX
      && isOffscreenCopy(left, axFrame: left, displays: displays)
      && isOffscreenCopy(right, axFrame: right, displays: displays)
  }

  /// The active copy alone can establish a mismatch, never permission to move.
  static func primaryBehindDivider(_ item: ClassifiedSourceItem, boundary: ItemFrame?,
    windows: [StatusWindowState]?) -> StatusWindowState? {
    let source = item.observation
    guard let boundary, let windows, let bundle = source.bundleIdentifier,
      item.identity.persistentKey == bundle, item.manageability != .protected,
      source.role == "AXMenuBarItem", source.processIdentifier > 0,
      let onscreen = source.isOnscreen, let id = source.statusWindowIdentifier, id > 0,
      let frame = source.frame, hiddenSide(frame, boundary: boundary) == true else { return nil }
    guard let window = windows.only(where: { $0.windowIdentifier == id }),
      window.processIdentifier == source.processIdentifier, window.isOnscreen == onscreen,
      selectedReturnFrameMatches(frame, window: window.frame),
      hiddenSide(window.frame, boundary: boundary) == true else { return nil }
    return window
  }

  /// macOS can restore a relaunched app to the far side of the expanded divider.
  /// Only its bound AX window can establish this. A visible mirror vetoes the move.
  static func isOffscreenReturn(_ item: ClassifiedSourceItem, boundary: ItemFrame?,
    windows: [StatusWindowState]?, displays: @autoclosure () -> [CGRect] = NativeMenuBarController.displayBounds) -> Bool {
    let source = item.observation
    guard let windows, let frame = source.frame,
      let window = primaryBehindDivider(item, boundary: boundary, windows: windows) else { return false }
    let owned = windows.filter { $0.processIdentifier == source.processIdentifier }
    guard owned.contains(where: \.isOnscreen) else { return true }
    let displays = displays()
    guard !window.isOnscreen || (outsideAllDisplays(frame, displays: displays)
      && outsideAllDisplays(window.frame, displays: displays)) else { return false }
    // The inactive copy can retain that same stale bit. Only a unique
    // status-sized copy left of its own row and clear of *every* display
    // can be disregarded. An unknown row or a real visible copy vetoes input.
    return owned.allSatisfy { copy in
      if copy.windowIdentifier == window.windowIdentifier || !copy.isOnscreen { return true }
      let bounds = copy.frame
      return copy.windowIdentifier > 0 && copy.menuBarRow == nil
        && windows.only(where: { $0.windowIdentifier == copy.windowIdentifier }) != nil
        && owned.only(where: { $0.frame.y == bounds.y }) != nil
        && bounds.width == window.frame.width && bounds.height <= 2 * frame.height
        && bounds.height >= frame.height / 2 && outsideAllDisplays(bounds, displays: displays)
        && displays.only(where: { $0.minY == bounds.y && bounds.maxX <= $0.minX }) != nil
    }
  }

  /// Input must still target the verified window. An inactive copy can go
  /// offscreen, but any new or moved onscreen copy invalidates the proof.
  static func offscreenReturnStillMatches(_ item: ClassifiedSourceItem, boundary: ItemFrame,
    verified: [StatusWindowState]?, live: [StatusWindow], displays: [CGRect]) -> Bool {
    let source = item.observation
    guard let verified, isOffscreenReturn(item, boundary: boundary, windows: verified, displays: displays),
      let bound = matchingStatusWindow(for: source, in: live),
      bound.binding.id == source.statusWindowIdentifier else { return false }
    return live.allSatisfy { window in
      guard window.binding.pid == source.processIdentifier, window.binding == bound.binding || window.isOnscreen
      else { return true }
      return verified.contains { $0.windowIdentifier == window.binding.id && $0.processIdentifier == source.processIdentifier
        && $0.frame == window.frame && $0.isOnscreen == window.isOnscreen }
    }
  }

  /// The same anchor can cross the launcher, or a protected neighbour can
  /// enter the gap. Recheck the visible row used to choose the insertion.
  static func returnDestinationStillMatches(_ verifiedRow: [StatusWindow], live: [StatusWindow],
    row: ItemFrame) -> Bool {
    sameStatusRow(verifiedRow.filter(\.isOnscreen), statusRow(in: live, on: row, visibleOnly: true))
  }

  /// A previous release can land between the last visibility check and
  /// the drag. Do not adopt a newly hidden window as a fresh drag origin.
  static func hideSourceStillMatches(_ source: StatusWindowBinding, verifiedRow: [StatusWindow],
    live: [StatusWindow], row: ItemFrame) -> Bool {
    verifiedRow.contains { $0.binding == source && $0.isOnscreen }
      && returnDestinationStillMatches(verifiedRow, live: live, row: row)
  }

  /// Permanently show only this source, keeping the expanded separator and other hidden sources in place.
  func showWhileConcealed(_ original: ClassifiedSourceItem,
    placement: VisiblePlacement = .leftmost, returningMenuBarItem: Bool = false, requireSingleWindow: Bool = false,
    validateInventory: (InventorySnapshot) throws -> Void = { _ in }) async throws -> ClassifiedSourceItem {
    try beginConcealedPlacement()
    defer { isBusy = false }
    return try await showWhileConcealed(original, placement: placement,
      returningMenuBarItem: returningMenuBarItem, token: generation, requireSingleWindow: requireSingleWindow,
      validateInventory: validateInventory)
  }

  private func showWhileConcealed(_ original: ClassifiedSourceItem, placement: VisiblePlacement,
    returningMenuBarItem: Bool, token: Int, requireSingleWindow: Bool = false,
    validateInventory: (InventorySnapshot) throws -> Void = { _ in }) async throws -> ClassifiedSourceItem {
    do {
      try await waitForIdleInput(token: token)
      let prepared = try await stableTarget(original, token: token,
        allowingClipped: true, allowingConcealed: true, returningMenuBarItem: returningMenuBarItem,
        requireSingleWindow: requireSingleWindow, validateInventory: validateInventory)
      guard prepared.item.observation.statusWindowIdentifier == original.observation.statusWindowIdentifier
        else { throw NativeMenuActionError.inventoryUnavailable }
      let before = prepared.environment
      let source = prepared.item.observation
      guard isConcealed, let key = prepared.item.identity.persistentKey else {
        throw NativeMenuActionError.placementInterrupted
      }
      let alreadyVisible = Self.isVerifiedVisible(source, boundary: before.boundary, safeFrame: before.safeFrame,
        displayFrame: before.displayFrame, occlusionFrame: before.occlusionFrame)
      if alreadyVisible, case .leftmost = placement {
        _ = try statusWindow(for: source, requiringOnscreen: true)
        concealedSourcePIDs.removeValue(forKey: key)
        return prepared.item
      }
      guard alreadyVisible || returningMenuBarItem || isBehindBoundary(prepared.item) == true else {
        throw MenuBarFailure(L("The selected item is not safely visible. Other hidden items remain hidden."))
      }
      let windows = statusWindows()
      if requireSingleWindow { try Self.verifySingleDragWindow(source, in: windows) }
      let sourceWindow = try statusWindow(for: source, in: windows)
      let anchorItem = try Self.visiblePlacementAnchor(for: placement, in: prepared.snapshot.items,
        excluding: source.runtimeID, boundary: before.boundary, launcher: before.launcher, safeFrame: before.safeFrame,
        displayFrame: before.displayFrame, occlusionFrame: before.occlusionFrame)
      let anchor = try anchorItem.map { try statusWindow(for: $0.observation, requiringOnscreen: true, in: windows) }
        ?? before.launcherWindow
      let anchorFrame = try statusWindowFrame(anchor, in: windows)
      let sourceFrame = try statusWindowFrame(sourceWindow, in: windows)
      guard alreadyVisible || Self.canShowWhileConcealed(sourceWidth: sourceFrame.width,
        anchor: anchorFrame, boundary: before.boundary, safeFrame: before.safeFrame) else {
        throw MenuBarFailure(L("There is not enough space to show this item safely beside TrayNook. Other hidden items remain hidden."))
      }
      let visible = prepared.snapshot.items.filter {
        $0.observation.runtimeID != source.runtimeID
          && Self.isVerifiedVisible($0.observation, boundary: before.boundary, safeFrame: before.safeFrame,
            displayFrame: before.displayFrame, occlusionFrame: before.occlusionFrame)
      }
      let anchorX = anchorItem?.observation.frame?.minX ?? before.launcher.minX
      let predecessor = try visible.filter { $0.observation.frame!.minX < anchorX }
        .max { $0.observation.frame!.minX < $1.observation.frame!.minX }
        .map { try statusWindow(for: $0.observation, requiringOnscreen: true, in: windows) }
      let fallback: StatusWindowBinding
      if alreadyVisible {
        fallback = try visible.filter { $0.observation.frame!.minX > source.frame!.minX }
          .min { $0.observation.frame!.minX < $1.observation.frame!.minX }
          .map { try statusWindow(for: $0.observation, requiringOnscreen: true, in: windows) }
          ?? before.launcherWindow
      } else { fallback = before.boundaryWindow }
      let windowBindings = Self.sortedBindings(windows)
      guard try checkedEnvironment(allowingExpanded: true) == before else {
        throw MenuBarFailure(L("The menu bar changed before the action. Try again."))
      }
      try await moveTargeted(source: sourceWindow, anchor: anchor, fallback: fallback, token: token,
        requireSingleWindow: requireSingleWindow, offscreenReturn: returningMenuBarItem ? (prepared, sourceFrame) : nil)
      let moved = try await visibleLanding(of: prepared, window: sourceWindow, bindings: windowBindings,
        token: token, destination: .placement(anchor: anchor, predecessor: predecessor))
      concealedSourcePIDs.removeValue(forKey: key)
      return moved
    } catch {
      releasePointer()
      throw error
    }
  }

  private enum VisibleDestination {
    case promotion(from: PromotionLanding)
    case placement(anchor: StatusWindowBinding, predecessor: StatusWindowBinding?)
  }

  // A horizontal slide invalidates this sample, but can settle before the landing deadline.
  static func landingFramesSettled(_ pairs: (ItemFrame, ItemFrame)...) throws -> Bool {
    var settled = true
    for (before, after) in pairs {
      guard before.isUsable, after.isUsable, before.hasSameSizeAndRow(as: after) else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      if before.x != after.x { settled = false }
    }
    return settled
  }

  struct PromotionLanding: Equatable {
    let icon: ItemFrame
    let window: ItemFrame
    let boundary: ItemFrame
    let launcher: ItemFrame

    // A drag only moves the item horizontally. Ignore intermediate sizes
    // and rows until the original geometry returns on the same display.
    func matchesOriginalGeometry(_ original: Self) -> Bool {
      icon.hasSameSizeAndRow(as: original.icon) && window.hasSameSizeAndRow(as: original.window)
        && boundary.hasSameSizeAndRow(as: original.boundary) && launcher.hasSameSizeAndRow(as: original.launcher)
    }

    func confirms(_ previous: Self?, from original: Self) -> Bool {
      self == previous && matchesOriginalGeometry(original)
    }
  }

  // A missing bundle lookup is inconclusive only while every window and PID
  // is still present. A later sample must match the original bindings exactly.
  static func landingBindingsReady(_ expected: [StatusWindowBinding], current: [StatusWindowBinding]) throws -> Bool {
    if expected == current { return true }
    guard expected.elementsEqual(current, by: { prior, live in
      prior.id == live.id && prior.pid == live.pid && (prior.bundle == live.bundle || live.bundle == nil)
    }) else { throw NativeMenuActionError.inventoryUnavailable }
    return false
  }

  /// AX can lag WindowServer after a drag. Bracket every AX lookup with fresh
  /// window and control reads, including retries for a sibling at the old slot.
  private func visibleLanding(of target: StableTarget, window: StatusWindowBinding,
    bindings: [StatusWindowBinding], token: Int, destination: VisibleDestination) async throws -> ClassifiedSourceItem {
    let source = target.item.observation
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
    var candidate: PromotionLanding?
    while ContinuousClock.now < deadline {
      try checkOperation(token)
      let previous = candidate
      candidate = nil
      let current = try checkedEnvironment(allowingExpanded: true)
      let beforeAX = statusWindows()
      let stable: Bool
      switch destination {
      case .promotion: stable = current.sameDisplay(as: target.environment)
      case .placement: stable = isConcealed && current.sameControls(as: target.environment)
      }
      guard stable else {
        throw MenuBarFailure(L("The item's native window changed. Other hidden items remain hidden."))
      }
      guard try Self.landingBindingsReady(bindings, current: Self.sortedBindings(beforeAX)) else {
        try await pause(0.02, token: token)
        continue
      }
      let windowFrame = try statusWindowFrame(window, in: beforeAX)
      if let frame = try? await Self.selectedFrame(source, expectedFrame: windowFrame, deadline: deadline) {
        try checkOperation(token)
        let verified = statusWindows()
        let after = try checkedEnvironment(allowingExpanded: true)
        guard after.sameControls(as: current) else { throw NativeMenuActionError.inventoryUnavailable }
        // Only repeat the reads. The drag was already delivered.
        guard try Self.landingBindingsReady(bindings, current: Self.sortedBindings(verified)) else {
          try await pause(0.02, token: token)
          continue
        }
        let verifiedFrame = try statusWindowFrame(window, in: verified)
        let moved = RawSourceItemObservation(runtimeID: source.runtimeID,
          processIdentifier: source.processIdentifier, bundleIdentifier: source.bundleIdentifier,
          applicationName: source.applicationName, role: source.role,
          frame: frame, actions: source.actions, metadata: source.metadata,
          observedOrder: source.observedOrder, isOnscreen: true, statusWindowIdentifier: window.id)
        let landed: Bool
        switch destination {
        case .promotion:
          landed = windowFrame == verifiedFrame && current == after && current.safeFrame.contains(frame)
        case .placement(let anchor, let predecessor):
          landed = try Self.landingFramesSettled((windowFrame, verifiedFrame),
            (current.boundary, after.boundary), (current.launcher, after.launcher))
            && Self.isVerifiedVisible(moved, boundary: current.boundary, safeFrame: current.safeFrame,
            displayFrame: current.displayFrame, occlusionFrame: current.occlusionFrame)
            && frame.maxX <= statusWindowFrame(anchor, in: verified).minX + 2
            && (predecessor.map { frame.minX >= (try statusWindowFrame($0, in: verified)).maxX - 2 } ?? true)
        }
        if landed, (try? statusWindow(for: moved, requiringOnscreen: true, in: verified)) == window {
          // Both sides of a fast AX read can see the same animation frame.
          // Confirm on the next poll before preparing a click. A missed or
          // unstable poll breaks the pair. Never repeat the move.
          if case .promotion(let original) = destination {
            let sample = PromotionLanding(icon: frame, window: windowFrame,
              boundary: current.boundary, launcher: current.launcher)
            guard sample.confirms(previous, from: original) else {
              candidate = sample
              try await pause(0.02, token: token)
              continue
            }
          }
          return ClassifiedSourceItem(observation: moved, identity: target.item.identity,
            manageability: target.item.manageability)
        }
      }
      try await pause(0.02, token: token)
    }
    switch destination {
    case .promotion:
      throw MenuBarFailure(L("macOS could not show this item safely. Its return position is retained; other hidden items remain hidden."))
    case .placement:
      throw MenuBarFailure(L("macOS did not move this item to its saved section. Command-drag it to the right of the tray icon, then retry."))
    }
  }

  private static func sortedBindings(_ windows: [StatusWindow]) -> [StatusWindowBinding] {
    windows.map(\.binding).sorted { $0.id < $1.id }
  }

  /// A plain bundle identifies the saved placement. A cached callback must
  /// still match its original window. Only a fresh activation scan can
  /// establish that two of the selected app's display copies exchanged slots.
  static func preservesProxySelection(original: ClassifiedSourceItem, current: ClassifiedSourceItem,
    beforeRowChange: [StatusWindowState]? = nil, afterRowChange: [StatusWindowState]? = nil,
    displays: @autoclosure () -> [CGRect] = []) -> Bool {
    guard preservesSourceIdentity(original: original, current: current) else { return false }
    let old = original.observation, new = current.observation
    guard original.identity.persistentKey == old.bundleIdentifier else { return true }
    guard let id = old.actionWindowIdentifier, id > 0,
      let selected = new.actionWindowIdentifier, selected > 0 else { return false }
    if id == selected { return true }

    // Offscreen windows lack measured menu-bar rows. Keep both bindings
    // unchanged and require distinct rows, even if AX reports only one item.
    guard let beforeRowChange, let afterRowChange, let oldFrame = old.frame, let newFrame = new.frame
    else { return false }
    func owned(_ windows: [StatusWindowState]) -> [StatusWindowState] {
      windows.filter { $0.processIdentifier == old.processIdentifier }
        .sorted { $0.windowIdentifier < $1.windowIdentifier }
    }
    let windows = owned(beforeRowChange), currentWindows = owned(afterRowChange)
    guard windows.count == currentWindows.count,
      beforeRowChange.hasUniqueWindowIDs, afterRowChange.hasUniqueWindowIDs,
      let first = windows.first(where: { $0.windowIdentifier == id }),
      let next = currentWindows.first(where: { $0.windowIdentifier == selected }),
      first.isOnscreen == old.isOnscreen, next.isOnscreen == new.isOnscreen, first.frame.width == next.frame.width,
      selectedReturnFrameMatches(oldFrame, window: first.frame),
      selectedReturnFrameMatches(newFrame, window: next.frame) else { return false }
    let aligned = first.frame.y == next.frame.y
    if windows != currentWindows || first.isOnscreen || next.isOnscreen || aligned {
      let bounds = displays()
      // Only visibility can change. A selected copy marked offscreen in
      // both observations can be clipped inside its display.
      guard !bounds.isEmpty else { return false }
      if aligned {
        guard windows.count == 2, alignedCopies(first.frame, next.frame, displays: bounds) else { return false }
      } else if Set(windows.map(\.frame.y)).count != windows.count { return false }
      for (prior, live) in zip(windows, currentWindows) {
        guard prior.windowIdentifier == live.windowIdentifier, prior.frame == live.frame,
          prior.frame.width == first.frame.width, prior.menuBarRow == nil, live.menuBarRow == nil
        else { return false }
        let ax: ItemFrame
        switch prior.windowIdentifier {
        case id: ax = oldFrame
        case selected: ax = newFrame
        default: ax = prior.frame
        }
        if !aligned && !prior.isOnscreen && !live.isOnscreen && [id, selected].contains(prior.windowIdentifier) { continue }
        guard isOffscreenCopy(prior.frame, axFrame: ax, displays: bounds) else { return false }
      }
    }
    return aligned || windows.allSatisfy { window in
      [first, next].allSatisfy { source in
        window.windowIdentifier == source.windowIdentifier
          || window.frame.maxY <= source.frame.y || window.frame.y >= source.frame.maxY
      }
    }
  }

  /// AppKit can exchange the windows on two displays without changing the
  /// active row. Both IDs must have existed before the click and traded
  /// their exact offscreen frames. A new ID never inherits the selection.
  private static func exchangedHiddenCopies(original: ClassifiedSourceItem, current: ClassifiedSourceItem,
    before: [StatusWindowState], after: [StatusWindowState], displays: [CGRect]) -> Bool {
    let old = original.observation, new = current.observation
    guard preservesSourceIdentity(original: original, current: current),
      let bundle = old.bundleIdentifier, original.identity.persistentKey == bundle,
      new.bundleIdentifier == bundle, old.role == "AXMenuBarItem", new.role == old.role,
      let ax = old.frame, ax == new.frame,
      let id = old.statusWindowIdentifier, let selected = new.statusWindowIdentifier,
      id > 0, selected > 0, id != selected else { return false }
    let previous = before.filter { $0.processIdentifier == old.processIdentifier }
    let latest = after.filter { $0.processIdentifier == old.processIdentifier }
    guard previous.count == latest.count,
      Set(before.map(\.windowIdentifier)).count == before.count,
      Set(after.map(\.windowIdentifier)).count == after.count,
      let source = previous.first(where: { $0.windowIdentifier == id }),
      let mirror = previous.first(where: { $0.windowIdentifier == selected }),
      let active = latest.first(where: { $0.windowIdentifier == selected }),
      let other = latest.first(where: { $0.windowIdentifier == id }),
      [source, mirror, active, other].allSatisfy({ $0.menuBarRow == nil }),
      source.isOnscreen == old.isOnscreen, active.isOnscreen == new.isOnscreen,
      source.frame == active.frame, mirror.frame == other.frame,
      source.frame.width == mirror.frame.width, selectedReturnFrameMatches(ax, window: source.frame),
      source.frame.maxY <= mirror.frame.y || mirror.frame.maxY <= source.frame.y
        || (previous.count == 2 && alignedCopies(source.frame, mirror.frame, displays: displays)),
      isOffscreenCopy(source.frame, axFrame: ax, displays: displays),
      isOffscreenCopy(mirror.frame, axFrame: mirror.frame, displays: displays)
    else { return false }
    // Additional displays may keep their own copies. A third changed
    // binding, or another window on either selected row, is ambiguous.
    return previous.allSatisfy { copy in
      if copy == source || copy == mirror { return true }
      return copy.windowIdentifier > 0 && latest.contains(copy) && copy.menuBarRow == nil
        && copy.frame.width == source.frame.width
        && previous.allSatisfy { $0 == copy || $0.frame.maxY <= copy.frame.y || copy.frame.maxY <= $0.frame.y }
        && isOffscreenCopy(copy.frame, axFrame: copy.frame, displays: displays)
    }
  }

  static func validateProxySelection(_ original: ClassifiedSourceItem, in snapshot: InventorySnapshot,
    beforeRowChange: [StatusWindowState]? = nil, beforeWindowSwap: [StatusWindowState]? = nil,
    activation: Activation = .primary, displays: @autoclosure () -> [CGRect] = NativeMenuBarController.displayBounds) throws {
    if let current = snapshot.items.only(where: { $0.identity.persistentKey == original.identity.persistentKey }) {
      if activation.usesMouse && (original.observation.overlappingWindowIdentifier != nil
        || current.observation.overlappingWindowIdentifier != nil) {
        throw NativeMenuActionError.inventoryUnavailable
      }
      if preservesProxySelection(original: original, current: current,
        beforeRowChange: beforeRowChange, afterRowChange: snapshot.statusWindows,
        displays: activation.usesMouse ? [] : displays()) { return }
      if !activation.usesMouse, snapshot.layoutReadiness != .unavailable,
        snapshot.timedOutOwners?.contains(where: {
          $0.processIdentifier == original.observation.processIdentifier
            || $0.bundleIdentifier == original.observation.bundleIdentifier
        }) != true,
        let beforeWindowSwap, let after = snapshot.statusWindows,
        exchangedHiddenCopies(original: original, current: current,
          before: beforeWindowSwap, after: after, displays: displays()) {
        nativeLog.notice("verified exchange of hidden display copies before activation")
        return
      }
    }
    nativeLog.notice("activation refused: dropdown selection changed")
    throw NativeMenuActionError.inventoryUnavailable
  }

  /// A concealed singleton can stop answering AX indefinitely. Account for
  /// its windows as obstacles only, never as sources or return anchors.
  static func coversDropdownTimeouts(_ snapshot: InventorySnapshot, concealedSources: [String: Int32],
    displays: [CGRect], selecting item: ClassifiedSourceItem? = nil) -> Bool {
    guard snapshot.isFresh() else { return false }
    if let item, snapshot.timedOutOwners?.contains(where: {
      $0.processIdentifier == item.observation.processIdentifier || $0.bundleIdentifier == item.observation.bundleIdentifier
    }) == true { return false }
    return snapshot.coversTimeouts { bundle, pid, windows in
      guard !bundle.hasPrefix("com.apple."), concealedSources[bundle] == pid,
        Set(windows.map(\.frame.y)).count == windows.count else { return false }
      return windows.allSatisfy { window in
        let frame = window.frame
        return frame.width == windows.first?.frame.width && outsideAllDisplays(frame, displays: displays)
          && displays.only(where: { $0.minY == frame.y && frame.maxX <= $0.minX }) != nil
      }
    }
  }

  func coversDropdownTimeouts(_ snapshot: InventorySnapshot, selecting item: ClassifiedSourceItem? = nil) -> Bool {
    if !isConcealed {
      guard let item else { return false }
      return Self.canOpenWithoutMoving(item, in: snapshot)
    }
    return Self.coversDropdownTimeouts(snapshot, concealedSources: concealedSourcePIDs,
      displays: Self.displayBounds, selecting: item)
  }

  /// On launch an unrelated owner can be clipped on one display and
  /// visible on another. Only an already visible, uniquely bound source
  /// can open while layout recovery waits. This cannot authorize a drag.
  static func canOpenWithoutMoving(_ original: ClassifiedSourceItem, in snapshot: InventorySnapshot) -> Bool {
    guard snapshot.isFresh(), let failures = snapshot.measuredTimeouts,
      let key = original.identity.persistentKey,
      let item = snapshot.items.only(where: { $0.identity.persistentKey == key }),
      preservesProxySelection(original: original, current: item), item.manageability != .protected,
      item.observation.role == "AXMenuBarItem", item.observation.isOnscreen == true,
      let id = item.observation.statusWindowIdentifier, let frame = item.observation.frame,
      let window = snapshot.statusWindows?.only(where: { $0.windowIdentifier == id }),
      window.processIdentifier == item.observation.processIdentifier, window.isOnscreen,
      selectedReturnFrameMatches(frame, window: window.frame) else { return false }
    return failures.allSatisfy { $0.processIdentifier != item.observation.processIdentifier
      && $0.bundleIdentifier != item.observation.bundleIdentifier }
  }

  enum Activation {
    case primary, secondary, inPlace, mouse, secondaryMouse

    var usesMouse: Bool { self == .mouse || self == .secondaryMouse }
    var showsIcon: Bool { self != .inPlace }

    func action(in actions: [String]) -> String? {
      if (self == .primary || self == .inPlace) && actions.contains(kAXPressAction as String) {
        return kAXPressAction as String
      }
      if !usesMouse && actions.contains(kAXShowMenuAction as String) { return kAXShowMenuAction as String }
      return nil
    }

    func needsPromotion(_ item: RawSourceItemObservation, safeFrame: ItemFrame) -> Bool {
      guard showsIcon else { return false }
      guard item.isOnscreen == true, let frame = item.frame else { return true }
      return !safeFrame.contains(frame)
    }
  }

  /// Command selection uses verified placement. Preserve the raw visibility
  /// bit separately on the window for every subsequent identity check.
  enum InPlaceActivation: Sendable {
    case visible, hidden

    func canUseOpenCommand(for action: String, activation: Activation) -> Bool {
      activation == .inPlace && self == .hidden && action == kAXPressAction as String
    }
  }

  /// Keep the raw owner list as well as the scanner's filtered icon candidates.
  /// A status-level panel can belong to the same process as several icons.
  struct ActivationInventory {
    let snapshot: InventorySnapshot
    let before: [StatusWindow]

    func matches(_ live: [StatusWindow], candidates: [StatusWindowState], bound: Set<UInt32>,
      bundle: String, displays: [CGRect]) -> Bool {
      guard before.count == live.count else { return false }
      var remaining = Set(candidates.map(\.windowIdentifier))
      var seen = Set<UInt32>()
      for window in live {
        let id = window.binding.id
        guard id > 0, seen.insert(id).inserted, window.binding.bundle == bundle,
          let prior = before.only(where: { $0.binding == window.binding }),
          prior.frame == window.frame else { return false }
        guard let scanned = candidates.first(where: { $0.windowIdentifier == id }) else {
          // A floating panel is irrelevant only if the scanner actually
          // saw it, excluded it from menu bar candidates, and it stayed put.
          guard snapshot.statusWindowRuntimeIDs.contains(id), prior.isOnscreen == window.isOnscreen,
            displays.contains(where: { ItemFrame($0).contains(window.frame) && window.frame.y > $0.minY })
          else { return false }
          continue
        }
        guard scanned.frame == prior.frame, scanned.isOnscreen == prior.isOnscreen else { return false }
        // An inactive offscreen copy can settle while AX reads the menu.
        if window.isOnscreen != prior.isOnscreen && (window.isOnscreen || bound.contains(id)) { return false }
        remaining.remove(id)
      }
      return remaining.isEmpty
    }
  }

  fileprivate struct AccessibilityAction {
    let activation: Activation
    let name: String
    let placement: InPlaceActivation
    let environment: MenuBarEnvironment
    let window: StatusWindow
    let inventory: ActivationInventory?
  }

  /// Carry the verified row and window through menu observation setup.
  /// A later read can veto the action, never switch it to a mouse click.
  struct PreparedActivation {
    fileprivate let item: ClassifiedSourceItem
    fileprivate let token: Int
    fileprivate let route: Route

    fileprivate var showsIcon: Bool {
      if case .accessibility(let action) = route { return action.activation.showsIcon }
      return true
    }

    fileprivate enum Route {
      case accessibility(AccessibilityAction)
      case mouse(secondary: Bool)
    }
  }

  private func finishActivationStep(keepSeparator: Bool = false) {
    isBusy = false
    if !keepSeparator, !isConcealed, pendingActivation == nil, let separator {
      Self.setVisiblePreservingPosition(separator, visible: false)
    }
  }

  func prepareActivation(_ original: ClassifiedSourceItem, activation: Activation) async throws -> PreparedActivation {
    try await prepareActivation(original, activation: activation) {
      try Self.validateProxySelection(original, in: $0, activation: activation)
    }
  }

  // An unrelated app can miss an AX query or disappear from one owner lookup.
  // Discard the whole sample, including the native reads on either side of it.
  static func retryBeforePromotion<T>(until deadline: ContinuousClock.Instant, canRetry: () -> Bool,
    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(80)) },
    prepare: () async throws -> T) async throws -> T {
    for attempt in 1...3 {
      try Task.checkCancellation()
      guard .now < deadline else { break }
      do { return try await prepare() }
      catch NativeMenuActionError.inventoryUnavailable {
        try Task.checkCancellation()
        guard attempt < 3, canRetry(), .now < deadline else { break }
        try await pause()
        try Task.checkCancellation()
        guard canRetry() else { break }
      }
    }
    throw NativeMenuActionError.inventoryUnavailable
  }

  func prepareActivation(_ original: ClassifiedSourceItem, activation: Activation,
    validateInventory: @MainActor (InventorySnapshot) throws -> Void) async throws -> PreparedActivation {
    guard !isBusy, !activation.showsIcon || pendingActivation == nil else {
      throw MenuBarFailure(L("Finish the current item interaction before opening another item."))
    }
    isBusy = true
    var preparedForActivation = false
    defer { finishActivationStep(keepSeparator: preparedForActivation) }
    let token = generation
    if let separator, !separator.isVisible {
      Self.setVisiblePreservingPosition(separator, visible: true)
      try await pause(0.25, token: token)
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    let revision = targetedDragRevision
    var rejectedSelection = false
    let result = try await Self.retryBeforePromotion(until: deadline, canRetry: {
      !rejectedSelection && self.generation == token && self.targetedDragRevision == revision
        && (!activation.showsIcon || self.pendingActivation == nil)
    }) {
      try self.checkOperation(token)
      return try await self.prepareSelection(original, activation: activation, token: token, deadline: deadline) { snapshot in
        do { try validateInventory(snapshot) }
        catch { rejectedSelection = true; throw error }
      }
    }
    preparedForActivation = true
    return result
  }

  private func prepareSelection(_ original: ClassifiedSourceItem, activation: Activation, token: Int,
    deadline: ContinuousClock.Instant, validateInventory: (InventorySnapshot) throws -> Void)
    async throws -> PreparedActivation {
    var prepared = try await stableTarget(original, token: token,
      allowingClipped: true, allowingConcealed: true, forActivation: true, deadline: deadline)
    var needsPromotion: Bool {
      activation.needsPromotion(prepared.item.observation, safeFrame: prepared.environment.safeFrame)
    }
    if needsPromotion && !Self.physicalInputIsIdle(recentMovement: true) {
      try await waitForIdleInput(token: token)
      // An actual input wait can outlive the snapshot used for capacity checks.
      prepared = try await stableTarget(original, token: token,
        allowingClipped: true, allowingConcealed: true, forActivation: true, deadline: deadline)
    }
    try validateInventory(prepared.snapshot)
    try checkOperation(token)
    if activation.usesMouse {
      let route = PreparedActivation.Route.mouse(secondary: activation == .secondaryMouse)
      let item = needsPromotion ? try await promote(prepared, token: token, deadline: deadline) : prepared.item
      return PreparedActivation(item: item, token: token, route: route)
    }

    let source = prepared.item.observation
    guard let action = activation.action(in: source.actions) else {
      throw MenuBarFailure(L("This icon has no matching Accessibility action. Right-click it to open it with the mouse."))
    }
    let live = statusWindows()
    let inventory = ActivationInventory(snapshot: prepared.snapshot,
      before: prepared.windowsBeforeScan.filter { $0.binding.pid == source.processIdentifier })
    guard let window = Self.matchingActionWindow(for: source, in: live),
      Self.promotionSourceStillMatches(window.binding, item: prepared.item, before: prepared.windowsBeforeScan,
        live: live, usingActionBinding: true),
      let placement = inPlaceActivation(prepared.item, window: window, environment: prepared.environment,
        inventory: inventory, live: live) else {
      nativeLog.notice("activation refused: unverified icon placement or changed native window")
      throw NativeMenuActionError.inventoryUnavailable
    }

    // A native menu anchors to the status window. Even an AXPress needs
    // a visible source unless the user explicitly chose the in-place action.
    if needsPromotion {
      let moved = try await promote(prepared, token: token, deadline: deadline)
      let environment = try checkedEnvironment(allowingExpanded: true)
      guard environment.sameControls(as: prepared.environment),
        let landed = Self.matchingStatusWindow(for: moved.observation, in: statusWindows(), requiringOnscreen: true),
        landed.binding == window.binding, moved.observation.statusWindowIdentifier == landed.binding.id,
        let frame = moved.observation.frame, environment.safeFrame.contains(frame)
      else { throw NativeMenuActionError.inventoryUnavailable }
      let request = AccessibilityAction(activation: activation, name: action, placement: .visible,
        environment: environment, window: landed, inventory: nil)
      return PreparedActivation(item: moved, token: token, route: .accessibility(request))
    }
    let request = AccessibilityAction(activation: activation, name: action, placement: placement,
      environment: prepared.environment, window: window, inventory: inventory)
    return PreparedActivation(item: prepared.item, token: token, route: .accessibility(request))
  }

  private func inPlaceActivation(_ item: ClassifiedSourceItem, window: StatusWindow, environment: MenuBarEnvironment,
    inventory: ActivationInventory?, live: [StatusWindow]) -> InPlaceActivation? {
    Self.inPlaceActivation(item, window: window, concealedSources: isConcealed ? concealedSourcePIDs : [:],
      boundary: environment.boundary, safeFrame: environment.safeFrame, display: environment.displayFrame,
      occlusion: environment.occlusionFrame, inventory: inventory, live: live, displays: Self.displayBounds)
  }

  static func inPlaceActivation(_ item: ClassifiedSourceItem, window: StatusWindow,
    concealedSources: [String: Int32], boundary: ItemFrame, safeFrame: ItemFrame,
    display: ItemFrame, occlusion: ItemFrame? = nil, inventory: ActivationInventory?,
    live: [StatusWindow], displays: @autoclosure () -> [CGRect]) -> InPlaceActivation? {
    let source = item.observation
    guard let key = item.identity.persistentKey, item.manageability != .protected,
      source.role == kAXMenuBarItemRole as String, let frame = source.frame, frame.isUsable,
      window.binding.id > 0, window.binding.id == source.actionWindowIdentifier,
      window.binding.pid == source.processIdentifier, window.binding.bundle == source.bundleIdentifier,
      window.isOnscreen == source.isOnscreen, selectedReturnFrameMatches(frame, window: window.frame),
      isStatusWindowOnRow(window.frame, row: safeFrame) else { return nil }
    if window.isOnscreen && safeFrame.contains(frame) { return .visible }
    if isClipped(source, boundary: boundary, displayFrame: display, occlusionFrame: occlusion) {
      return window.isOnscreen ? .visible : .hidden
    }
    guard concealedSources[key] == source.processIdentifier,
      hiddenSide(frame, boundary: boundary) == true, hiddenSide(window.frame, boundary: boundary) == true
    else { return nil }
    if !window.isOnscreen && source.overlappingWindowIdentifier == nil { return .hidden }

    // WindowServer can leave a concealed icon marked onscreen. Verify the
    // selected icon independently of other icons or panels in this process.
    let bounds = displays()
    guard let inventory, bounds.contains(where: { ItemFrame($0) == display }), window.frame.y == display.y,
      frame.maxX <= display.minX, window.frame.maxX <= display.minX,
      outsideAllDisplays(frame, displays: bounds), outsideAllDisplays(window.frame, displays: bounds),
      hiddenActionStillMatches(item, inventory: inventory, live: live, display: display, displays: bounds)
    else { return nil }
    return .hidden
  }

  /// Require independent bindings for siblings before using stale visibility or overlapping copies.
  private static func hiddenActionStillMatches(_ item: ClassifiedSourceItem, inventory: ActivationInventory,
    live: [StatusWindow], display: ItemFrame, displays: [CGRect]) -> Bool {
    let snapshot = inventory.snapshot, source = item.observation
    guard snapshot.isFresh(), snapshot.permission == .granted, let verified = snapshot.statusWindows,
      let bundle = source.bundleIdentifier, let selected = source.frame,
      source.processIdentifier > 0, let key = item.identity.persistentKey,
      snapshot.items.only(where: { $0.identity.persistentKey == key }) == item,
      Set(verified.map(\.windowIdentifier)).count == verified.count else { return false }
    let group = snapshot.items.filter {
      $0.observation.bundleIdentifier == bundle && $0.observation.role == "AXMenuBarItem"
    }
    // IdentityAssessor ranks the whole bundle, including helper processes.
    // Only the clicked process can supply this action's native windows.
    guard (key == bundle) == (group.count == 1),
      Set(group.compactMap { $0.identity.persistentKey }).count == group.count,
      Set(group.compactMap { $0.observation.actionWindowIdentifier }).count == group.count,
      group.allSatisfy({ member in
        let peer = member.observation
        return verified.contains { $0.windowIdentifier == peer.actionWindowIdentifier
          && $0.processIdentifier == peer.processIdentifier && $0.isOnscreen == peer.isOnscreen }
      }) else { return false }
    let siblings = group.filter { $0.observation.processIdentifier == source.processIdentifier }
    let candidates = verified.filter { $0.processIdentifier == source.processIdentifier }
    let bound = Set(siblings.compactMap { $0.observation.actionWindowIdentifier })
    guard inventory.matches(live.filter { $0.binding.pid == source.processIdentifier },
      candidates: candidates, bound: bound, bundle: bundle, displays: displays) else { return false }
    for sibling in siblings {
      let peer = sibling.observation
      guard peer.bundleIdentifier == bundle, sibling.manageability != .protected,
        let id = peer.actionWindowIdentifier, id > 0, let frame = peer.frame,
        let icon = candidates.only(where: { $0.windowIdentifier == id }),
        icon.isOnscreen == peer.isOnscreen, icon.frame.y == display.y
      else { return false }
      if peer.overlappingWindowIdentifier != nil {
        guard peer.resolvingHiddenOverlap(in: verified).overlappingWindowIdentifier == id,
          candidates.filter({ selectedReturnFrameMatches(frame, window: $0.frame) }).allSatisfy({
            isOffscreenCopy($0.frame, axFrame: frame, displays: displays)
          }) else { return false }
      } else if candidates.only(where: { selectedReturnFrameMatches(frame, window: $0.frame) }) != icon {
        return false
      }
    }
    let primaries = candidates.filter { bound.contains($0.windowIdentifier) }
    for copy in candidates where !bound.contains(copy.windowIdentifier) && copy.isOnscreen {
      if copy.menuBarRow == nil {
        guard copy.windowIdentifier > 0, isOffscreenCopy(copy.frame, axFrame: copy.frame, displays: displays),
          primaries.contains(where: { $0.frame.width == copy.frame.width }),
          copy.frame.height <= 2 * selected.height, copy.frame.height >= selected.height / 2,
          candidates.filter({ $0.frame.y == copy.frame.y }).count <=
            primaries.count * displays.filter({ $0.minY == copy.frame.y }).count
        else { return false }
        continue
      }
      guard let row = copy.menuBarRow, row.y != display.y,
        let other = displays.only(where: { $0.minY == row.y }), row.x == other.minX, row.width == other.width,
        matchesSiblingRow(primaries, on: display, copies: candidates.filter { $0.frame.y == row.y },
          row: row, displays: displays) else { return false }
    }
    return true
  }

  /// An inactive display has no AX bindings. Accept a visible sibling there
  /// only if the entire owner row repeats, including the selected hidden slot.
  private static func matchesSiblingRow(_ primaries: [StatusWindowState], on display: ItemFrame,
    copies: [StatusWindowState], row: ItemFrame, displays: [CGRect]) -> Bool {
    guard copies.count == primaries.count, row.isUsable else { return false }
    for primary in primaries {
      guard let copy = copies.only(where: { $0.frame.width == primary.frame.width
        && row.maxX - $0.frame.maxX == display.maxX - primary.frame.maxX }),
        copy.frame.height == row.height else { return false }
      if let bar = primary.menuBarRow {
        guard primary.isOnscreen, display.contains(bar), bar.contains(primary.frame),
          copy.isOnscreen, copy.menuBarRow == row, row.contains(copy.frame) else { return false }
      } else {
        guard copy.menuBarRow == nil, isOffscreenCopy(copy.frame, axFrame: copy.frame, displays: displays)
        else { return false }
      }
    }
    return true
  }

  /// A reconnect can leave an obsolete hidden window under the active one.
  /// Resolve only for this handoff, including a neighbour used as a return
  /// anchor. Layout and sibling ranking still require ordinary bindings.
  private func handoffWindow(for item: ClassifiedSourceItem, in prepared: StableTarget,
    windows: [StatusWindow]) throws -> StatusWindowBinding {
    let source = item.observation
    guard source.overlappingWindowIdentifier != nil else {
      return try statusWindow(for: source, in: windows)
    }
    let inventory = ActivationInventory(snapshot: prepared.snapshot,
      before: prepared.windowsBeforeScan.filter { $0.binding.pid == source.processIdentifier })
    // The safe frame includes one point of vertical AX padding on each
    // edge. Compare native windows to the actual launcher row instead.
    let launcher = try statusWindowFrame(prepared.environment.launcherWindow, in: windows)
    guard let window = Self.matchingActionWindow(for: source, in: windows),
      window.frame.y == launcher.y, window.frame.height == launcher.height,
      inPlaceActivation(item, window: window, environment: prepared.environment,
        inventory: inventory, live: windows) == .hidden
    else { throw NativeMenuActionError.inventoryUnavailable }
    return window.binding
  }

  /// Reserve the original slot, then bring only the selected source beside the launcher.
  private func promote(_ prepared: StableTarget, token: Int, deadline: ContinuousClock.Instant)
    async throws -> ClassifiedSourceItem {
    let source = prepared.item.observation
    let environment = prepared.environment
    let sourceFrame = source.frame!
    // WindowServer can stay unchanged while the only AX item moves to a
    // sibling. Rebind before reserving a return or lifting either window.
    let windows = try await Self.recheckPromotion(source, row: prepared.row, safeFrame: environment.safeFrame,
      readFrame: { try await Self.selectedFrame(source, expectedFrame: sourceFrame, deadline: deadline) }, readWindows: {
        try self.checkOperation(token)
        guard try self.checkedEnvironment(allowingExpanded: true) == environment
        else { throw NativeMenuActionError.inventoryUnavailable }
        return self.statusWindows()
      })
    let sourceWindow = try handoffWindow(for: prepared.item, in: prepared, windows: windows)
    let selected = prepared.item
    let beforeScan = prepared.windowsBeforeScan
    guard Self.promotionSourceStillMatches(sourceWindow, item: selected,
      before: beforeScan, live: windows, usingActionBinding: true) else { throw NativeMenuActionError.inventoryUnavailable }
    let anchor = environment.launcherWindow
    let boundaryBinding = environment.boundaryWindow
    let anchorFrame = try statusWindowFrame(anchor, in: windows)
    let boundaryFrame = try statusWindowFrame(boundaryBinding, in: windows)
    let sourceOuterFrame = try statusWindowFrame(sourceWindow, in: windows)
    let width = sourceOuterFrame.width
    guard Self.canShowWhileConcealed(sourceWidth: width, anchor: anchorFrame,
      boundary: environment.boundary, safeFrame: environment.safeFrame),
      prepared.snapshot.items.allSatisfy({ item in
        guard item.observation.runtimeID != source.runtimeID,
          item.observation.isOnscreen != false, let frame = item.observation.frame,
          environment.safeFrame.contains(frame), frame.maxX <= environment.launcher.minX else { return true }
        return frame.minX - width >= environment.safeFrame.minX
      }) else {
      throw MenuBarFailure(L("There is not enough space to show this item safely beside TrayNook. Other hidden items remain hidden."))
    }
    var returnBinding: StatusWindowBinding?
    var returnFrame: ItemFrame?
    var leftNeighbor: RawSourceItemObservation?
    if boundaryFrame.minX > sourceOuterFrame.minX {
      returnBinding = boundaryBinding
      returnFrame = boundaryFrame
    }
    for item in prepared.snapshot.items {
      let observation = item.observation
      guard observation.runtimeID != source.runtimeID,
        let frame = observation.frame, frame.isUsable,
        frame.y < sourceFrame.maxY, frame.maxY > sourceFrame.y else { continue }
      if frame.minX < sourceFrame.minX &&
        frame.minX > (leftNeighbor?.frame?.minX ?? -.infinity) {
        leftNeighbor = observation
      }
      guard frame.minX > sourceFrame.minX,
        returnFrame == nil || frame.minX < returnFrame!.minX else { continue }
      let binding = try handoffWindow(for: item, in: prepared, windows: windows)
      let outerFrame = try statusWindowFrame(binding, in: windows)
      if outerFrame.minX > sourceOuterFrame.minX,
        returnFrame == nil || outerFrame.minX < returnFrame!.minX {
        returnBinding = binding
        returnFrame = outerFrame
      }
    }
    guard let returnBinding, let returnFrame else {
      throw MenuBarFailure(L("This item's original position cannot be restored safely. Other hidden items remain hidden."))
    }
    let alternateReturn: (binding: StatusWindowBinding, gap: Double, hidden: Bool)?
    if let leftNeighbor, leftNeighbor.role == kAXMenuBarItemRole as String,
      let window = Self.matchingStatusWindow(for: leftNeighbor, in: windows),
      leftNeighbor.statusWindowIdentifier == window.binding.id,
      let hidden = Self.hiddenSide(sourceOuterFrame, boundary: environment.boundary),
      Self.hiddenSide(window.frame, boundary: environment.boundary) == hidden,
      window.frame.maxX <= sourceOuterFrame.minX + 2,
      Self.windowsInGap(from: window.frame, to: sourceOuterFrame, windows: windows).isEmpty {
      alternateReturn = (window.binding, sourceOuterFrame.minX - window.frame.maxX, hidden)
    } else {
      alternateReturn = nil
    }
    // An offscreen status window may have no AX item. Dropping against
    // the far edge of an occupied gap would cross that window and could
    // never reproduce the recorded spacing. Use the clear edge if known.
    let obstacles = try Self.returnObstacles(source: sourceOuterFrame, right: returnFrame,
      windows: windows, hasLeft: alternateReturn != nil)
    let beforeDrag = targetedDragRevision
    let hidden = isConcealed && Self.hiddenSide(sourceOuterFrame, boundary: environment.boundary) == true
    pendingActivation = PendingActivation(source: prepared.item, sourceWindow: sourceWindow,
      returnWindow: returnBinding,
      originalGap: returnFrame.minX - (obstacles.last?.frame.maxX ?? sourceOuterFrame.maxX),
      alternateReturn: alternateReturn, returnObstacles: Set(obstacles.map(\.binding.id)),
      originalReturnRow: obstacles.isEmpty ? [] : Set(windows.lazy.filter {
        Self.isStatusWindowOnRow($0.frame, row: sourceOuterFrame)
      }.map(\.binding)))
    let windowBindings = Self.sortedBindings(windows)
    do {
      try await moveTargeted(source: sourceWindow, anchor: anchor,
        fallback: obstacles.isEmpty ? returnBinding : sourceWindow, token: token,
        validatePromotion: { live in
          // The same binding list is required after landing. Refuse before
          // pressing if the new list would already invalidate that check.
          Self.sortedBindings(live) == windowBindings
            && Self.promotionSourceStillMatches(sourceWindow, item: selected,
              before: beforeScan, live: live, usingActionBinding: true)
        })
      let original = PromotionLanding(icon: sourceFrame, window: sourceOuterFrame,
        boundary: environment.boundary, launcher: environment.launcher)
      let moved = try await visibleLanding(of: prepared, window: sourceWindow, bindings: windowBindings,
        token: token, destination: .promotion(from: original))
      // An interrupted lift may still be hidden in the wrong slot. Only a
      // confirmed promotion can later be put away independently.
      if hidden { pendingActivation?.hiddenPromotion = (environment.display, targetedDragRevision) }
      if isConcealed, source.statusWindowIdentifier == sourceWindow.id {
        pendingActivation?.promotedCopies = PromotedCopies(source: prepared.item, display: environment.display,
          before: prepared.snapshot, after: AccessibilityInventoryScanner.sourceStatusSnapshot())
      }
      return moved
    } catch {
      releasePointer()
      // A refused press never moved this item. Restoring the reserved slot
      // would undo a manual move that caused the refusal in the first place.
      if targetedDragRevision == beforeDrag {
        pendingActivation = nil
        if generation != token { throw CancellationError() }
      }
      throw error
    }
  }

  /// Deliver exactly one action. A native menu can hold AXPress past its timeout.
  func activatePrepared(_ selection: PreparedActivation,
    deliveryStarted: @MainActor () -> Void = {}) async throws {
    guard !isBusy else { throw MenuBarFailure(L("Another menu-bar action is in progress.")) }
    let prepared = selection.item
    let original = prepared.observation
    if selection.showsIcon, let pendingActivation {
      guard pendingActivation.source.observation.processIdentifier == original.processIdentifier,
        pendingActivation.source.identity.persistentKey == prepared.identity.persistentKey else {
        throw MenuBarFailure(L("Finish the current item interaction before opening another item."))
      }
    }
    isBusy = true
    defer { finishActivationStep() }
    let token = selection.token
    let secondary: Bool
    switch selection.route {
    case .accessibility(let action):
      try await waitForIdleInput(token: token, checkingPointer: false)
      try await performAccessibilityAction(prepared, action: action, token: token, deliveryStarted: deliveryStarted)
      return
    case .mouse(let right):
      secondary = right
      try await waitForIdleInput(token: token)
    }
    let stable = try await stableTarget(prepared, token: token, allowingConcealed: true, forActivation: true)
    // A visible proxy has no pending return record to pin its pointer target.
    guard let selected = original.statusWindowIdentifier,
      stable.item.observation.statusWindowIdentifier == selected
    else { throw NativeMenuActionError.inventoryUnavailable }
    guard stable.environment.safeFrame.contains(stable.item.observation.frame!),
      stable.item.observation.isOnscreen != false else {
      throw MenuBarFailure(L("The selected item is not safely visible. Other hidden items remain hidden."))
    }
    try await verifyPointerTarget(stable, token: token, allowingExpanded: true)
    let point = stable.item.observation.frame!.center
    try await post([.init(.mouseMoved, point),
      .init(secondary ? .rightMouseDown : .leftMouseDown, point),
      .init(secondary ? .rightMouseUp : .leftMouseUp, point)], secondary: secondary, token: token,
      interruption: .inputInterrupted, target: stable, allowingExpanded: true, deliveryStarted: deliveryStarted)
  }

  private func returnTarget(_ original: PendingActivation, bindings: [StatusWindowBinding], token: Int)
    async throws -> PendingActivation {
    guard let copies = original.promotedCopies, isConcealed,
      bindings.contains(where: { copies.ids.contains($0.id) && $0.pid == original.sourceWindow.pid }),
      activeDisplay != copies.display || !bindings.contains(original.sourceWindow) else { return original }
    let snapshot = try await freshInventory(token: token)
    let environment = try checkedEnvironment(allowingExpanded: true)
    guard environment.display == activeDisplay, environment.display != copies.display,
      let binding = copies.returnBinding(original: original.source, snapshot: snapshot,
        displayFrame: environment.displayFrame,
        originalDisplayConnected: Self.inventoryScreens().contains { $0.id == copies.display }),
      let item = snapshot.items.first(where: { $0.observation.statusWindowIdentifier == binding.id }),
      placementInspector(in: environment)(item).isVerifiedVisible else { throw NativeMenuActionError.inventoryUnavailable }
    // Keep the original slot in the pending record in case focus switches
    // back. On another row only the current expanded divider is an anchor.
    var target = original
    target.sourceWindow = binding
    target.returnWindow = environment.boundaryWindow
    target.originalGap = nil
    target.alternateReturn = nil
    target.returnObstacles = []
    target.originalReturnRow = []
    target.hiddenPromotion = nil
    return target
  }

  enum ReturnReason { case automatic, beforeNextActivation, explicit }

  func automaticReturnIsReady() async -> Bool {
    guard let pending = pendingActivation else { return true }
    guard Self.returnInputIsQuiet(),
      await NativeMenuInteraction.allowsAutomaticReturn(of: pending.sourceWindow.pid)
    else { return false }
    return !Task.isCancelled && pendingActivation?.operationID == pending.operationID
  }

  /// Only a verified placement acknowledges an interrupted promotion. Losing
  /// its window or dropping an obsolete pending record is not a return.
  @discardableResult
  func restoreActivation(_ trigger: ReturnReason = .explicit) async throws -> UUID? {
    guard let original = pendingActivation else { return nil }
    guard !isBusy else { throw MenuBarFailure(L("Another menu-bar action is in progress.")) }
    lastSelectedReturnRefusal = nil
    let bundle = original.source.observation.bundleIdentifier
    var outcome = DiagnosticHistory.Outcome.deferred
    var reason: DiagnosticHistory.Reason? = .unknown
    DiagnosticHistory.shared.record(.selectedReturn, outcome: .started,
      bundleIdentifier: bundle, operationID: original.operationID)
    defer {
      DiagnosticHistory.shared.record(.selectedReturn, outcome: Task.isCancelled ? .cancelled : outcome,
        reason: Task.isCancelled ? nil : reason, bundleIdentifier: bundle, operationID: original.operationID,
        selectedReturnRefusal: Task.isCancelled ? nil : lastSelectedReturnRefusal)
    }
    isBusy = true
    defer { finishActivationStep() }
    let token = generation
    for attempt in 0..<3 {
      var stage = DiagnosticHistory.SelectedReturnRefusal.operationState
      do {
        if attempt > 0 { try await pause(0.3, token: token) }
        try checkOperation(token)
        stage = .windowBindings
        let initialBindings = try restorationBindings()
        let pending = try await returnTarget(original, bindings: initialBindings, token: token)
        if !initialBindings.contains(where: { $0.id == pending.sourceWindow.id }) {
          guard pending.sourceWindow == original.sourceWindow else { throw NativeMenuActionError.inventoryUnavailable }
          pendingActivation = nil
          outcome = .completed; reason = .identityChanged
          return nil
        }
        guard initialBindings.contains(pending.sourceWindow) else {
          throw NativeMenuActionError.inventoryUnavailable
        }
        let target = try await stableRestorationTarget(pending.source, binding: pending.sourceWindow,
          token: token, markStage: { stage = $0 })
        let environment = target.environment
        // A previous return can miss its exact gap but still put the icon
        // away. Do not drag it again just to open the next dropdown item.
        if trigger == .beforeNextActivation && target.safelyHidden {
          pendingActivation = nil
          outcome = .completed; reason = nil
          return nil
        }
        let boundary = isConcealed ? environment.boundaryWindow : nil
        stage = .windowBindings
        let bindings = try restorationBindings()
        stage = .returnAnchor
        let preferredIsHidden: Bool
        if isConcealed, pending.returnWindow != boundary, bindings.contains(pending.returnWindow) {
          preferredIsHidden = Self.hiddenSide(try statusWindowFrame(pending.returnWindow),
            boundary: environment.boundary) == true
        } else { preferredIsHidden = true }
        func alternateIsInSection(_ frame: ItemFrame, boundary: ItemFrame) -> Bool {
          guard let alternate = pending.alternateReturn else { return false }
          return (!isConcealed || alternate.hidden)
            && Self.hiddenSide(frame, boundary: boundary) == alternate.hidden
        }
        // Keep the verified left neighbor first even if an intervening
        // window was replaced. Fall back to the original right neighbor
        // only after the recorded windows have left the gap.
        let remaining = pending.returnObstacles.intersection(bindings.lazy.map(\.id))
        guard let anchor = try Self.restorationAnchor(source: pending.sourceWindow,
          preferred: pending.returnWindow, boundary: boundary, current: bindings,
          preferredIsHidden: preferredIsHidden && remaining.isEmpty,
          preferAlternate: !pending.returnObstacles.isEmpty, alternate: pending.alternateReturn?.binding,
          alternateIsInSection: { binding in
            alternateIsInSection(try statusWindowFrame(binding), boundary: environment.boundary)
          }) else {
          guard pending.sourceWindow == original.sourceWindow else { throw NativeMenuActionError.inventoryUnavailable }
          pendingActivation = nil
          outcome = .completed; reason = .identityChanged
          return nil
        }
        let returningAfterNeighbor = anchor == pending.alternateReturn?.binding
        let originalGap = returningAfterNeighbor ? pending.alternateReturn?.gap
          : (anchor == pending.returnWindow ? pending.originalGap : nil)
        func restored(in windows: [StatusWindow]) throws -> Bool {
          let source = try statusWindowFrame(pending.sourceWindow, in: windows)
          let destination = try statusWindowFrame(anchor, in: windows)
          let currentBoundary = isConcealed || returningAfterNeighbor
            ? try checkedEnvironment(allowingExpanded: true).boundary : nil
          // The original window can be put away independently while AX
          // is unavailable. Respect that placement only before our first
          // return press. A drag we posted still needs exact verification.
          if let promotion = pending.hiddenPromotion, promotion.display == environment.display,
            promotion.revision == targetedDragRevision, isConcealed, let currentBoundary,
            windows.contains(where: { $0.binding == pending.sourceWindow && !$0.isOnscreen }),
            Self.hiddenSide(source, boundary: currentBoundary) == true { return true }
          guard Self.returnEdgeIsClear(destination: destination, afterLeft: returningAfterNeighbor,
            reserved: pending.returnObstacles, remaining: remaining,
            originalRow: pending.originalReturnRow, windows: windows) else {
            throw NativeMenuActionError.inventoryUnavailable
          }
          if returningAfterNeighbor, let currentBoundary {
            guard alternateIsInSection(destination, boundary: currentBoundary) else {
              throw NativeMenuActionError.inventoryUnavailable
            }
            guard alternateIsInSection(source, boundary: currentBoundary) else { return false }
          }
          return Self.restorationVerified(source: source, destination: destination,
            boundary: isConcealed ? currentBoundary : nil, originalGap: originalGap,
            afterDestination: returningAfterNeighbor)
        }
        try await Self.verifySelectedReturn(restored: {
          stage = .operationState
          try self.checkOperation(token)
          stage = .returnPosition
          return try restored(in: self.statusWindows())
        }, move: {
          try await Self.moveSelectedReturn(from: environment, waitForIdle: {
            stage = .operationState
            try await self.waitForIdleInput(token: token)
            guard Self.returnInputIsQuiet(automatically: trigger == .automatic)
            else { throw NativeMenuActionError.inputNotIdle }
          }, revalidate: {
            if pending.sourceWindow != original.sourceWindow {
              stage = .windowBindings
              let current = try await self.returnTarget(original, bindings: self.restorationBindings(), token: token)
              guard current.sourceWindow == pending.sourceWindow, current.returnWindow == pending.returnWindow
                else { throw NativeMenuActionError.inventoryUnavailable }
              try self.requireIdleInput()
            }
            let current = try await self.stableRestorationTarget(pending.source, binding: pending.sourceWindow,
              token: token, markStage: { stage = $0 })
            stage = .nativeStateChanged
            return current.environment
          }, interruptedByDisplay: {
            token != self.generation && self.pendingActivation?.operationID == original.operationID
          }, move: {
            stage = .returnAnchor
            if returningAfterNeighbor {
              guard alternateIsInSection(try self.statusWindowFrame(anchor), boundary: environment.boundary) else {
                throw NativeMenuActionError.inventoryUnavailable
              }
            } else if self.isConcealed, anchor != boundary {
              guard Self.hiddenSide(try self.statusWindowFrame(anchor), boundary: environment.boundary) == true else {
                throw NativeMenuActionError.inventoryUnavailable
              }
            }
            stage = .targetedMove
            // Use the usual divider release only when the original gap was
            // clear. Otherwise a cancelled return could cross a hidden window.
            let fallback = returningAfterNeighbor && pending.returnObstacles.isEmpty ? boundary ?? anchor : anchor
            try await self.moveTargeted(source: pending.sourceWindow, anchor: anchor,
              fallback: fallback, token: token,
              rightEdgeInHiddenSection: returningAfterNeighbor ? pending.alternateReturn?.hidden : nil,
              allowPress: {
                trigger != .automatic || (Self.returnInputIsQuiet()
                  && NativeMenuInteraction.allowsReturnPress(of: pending.sourceWindow.pid))
              },
              alreadyRestored: restored(in:))
          })
        }, pause: {
          stage = .operationState
          try await self.pause(0.02, token: token)
        }, confirmHidden: {
          guard trigger == .beforeNextActivation && self.isConcealed else { return false }
          let settled = try await self.stableRestorationTarget(pending.source, binding: pending.sourceWindow,
            token: token, markStage: { stage = $0 })
          stage = .returnPosition
          return settled.environment.display == environment.display && settled.safelyHidden
        })
        pendingActivation = nil
        outcome = .completed; reason = nil
        return original.operationID
      } catch let error as NativeMenuActionError where [.inputNotIdle, .inputInterrupted].contains(error) {
        reason = Self.diagnosticReason(error)
        guard attempt < 2 else { throw error }
        // The click dismissing a menu can overlap its return; retry only the move.
        nativeLog.notice("return interrupted; waiting for idle input")
      } catch {
        outcome = error is CancellationError ? .cancelled
          : (Self.shouldRetrySelectedReturn(after: error) ? .deferred : .failed)
        reason = Self.diagnosticReason(error)
        lastSelectedReturnRefusal = Self.selectedReturnRefusal(at: stage, outcome: outcome, reason: reason)
        if reason == .inventoryUnavailable {
          nativeLog.notice("selected return inventory refused: \(stage.rawValue, privacy: .public)")
        }
        throw error
      }
    }
    return nil
  }

  static func verifySelectedReturn(restored: () throws -> Bool, move: () async throws -> Void,
    pause: () async throws -> Void, now: () -> ContinuousClock.Instant = { .now },
    confirmHidden: () async throws -> Bool = { false }) async throws {
    var matched = try restored()
    if !matched { try await move() }
    // Both reads must agree. A transient match can disappear on confirmation
    // while the row is settling. Only poll the position again, never replay the move.
    let deadline = now().advanced(by: .milliseconds(500))
    while true {
      if try restored() {
        if matched { return }
        matched = true
      } else {
        matched = false
        guard now() < deadline else {
          // A new selection may itself have initiated this return. Only a
          // fresh AX binding bracketed by stable native reads can finish it.
          if try await confirmHidden() { return }
          throw MenuBarFailure(L("The item could not return to its original position. Try restoring it again; other hidden items remain hidden."),
            reason: .returnPositionUnverified)
        }
        try await pause()
      }
    }
  }

  static func selectedReturnRefusal(at stage: DiagnosticHistory.SelectedReturnRefusal,
    outcome: DiagnosticHistory.Outcome, reason: DiagnosticHistory.Reason?)
    -> DiagnosticHistory.SelectedReturnRefusal? {
    outcome == .failed || (outcome == .deferred && reason == .inventoryUnavailable) ? stage : nil
  }

  static func concealmentObstacles(_ error: Error) -> [ConcealmentObstacle]? {
    (error as? MenuBarFailure)?.obstacles
  }

  static func diagnosticReason(_ error: Error) -> DiagnosticHistory.Reason {
    switch error {
    case NativeMenuActionError.inputNotIdle: .inputNotIdle
    case NativeMenuActionError.inputInterrupted: .inputInterrupted
    case NativeMenuActionError.placementInterrupted: .placementInterrupted
    case NativeMenuActionError.inventoryUnavailable: .inventoryUnavailable
    case NativeMenuActionError.responseTimedOut: .responseTimedOut
    case let failure as MenuBarFailure: failure.reason
    default: .unknown
    }
  }

  // Returning an already-bound window needs fresh selected AX identity, not unrelated apps' AX trees.
  private func stableRestorationTarget(_ source: ClassifiedSourceItem, binding: StatusWindowBinding,
    token: Int, markStage: (DiagnosticHistory.SelectedReturnRefusal) -> Void) async throws
    -> (environment: MenuBarEnvironment, safelyHidden: Bool) {
    let restored = try await Self.readSelectedRestoration(readState: {
      markStage(.operationState)
      try self.checkOperation(token)
      try self.requirePermission()
      markStage(.controlGeometry)
      let environment = try self.checkedEnvironment(allowingExpanded: true)
      markStage(.sourceWindowState)
      guard let windows = AccessibilityInventoryScanner.sourceStatusSnapshot() else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      guard windows.hasUniqueWindowIDs,
        NSRunningApplication(processIdentifier: binding.pid)?.bundleIdentifier == binding.bundle,
        let window = windows.first(where: { $0.windowIdentifier == binding.id && $0.processIdentifier == binding.pid })
      else { throw NativeMenuActionError.inventoryUnavailable }
      return RestorationState(environment: environment, windows: windows, selected: window.frame)
    }, rebindSelected: { state in
      let windowFrame = state.selected
      markStage(.selectedAccessibility)
      let selected: ItemFrame
      do {
        selected = try await Self.selectedFrame(source.observation, expectedFrame: windowFrame)
      } catch is CancellationError { throw CancellationError() }
      catch { throw NativeMenuActionError.inventoryUnavailable }
      guard Self.selectedReturnFrameMatches(selected, window: windowFrame) else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      return selected
    }, onStateChanged: { markStage(.nativeStateChanged) })
    let environment = restored.state.environment
    let owner = source.identity.persistentKey.flatMap { concealedSourcePIDs[$0] }
    let hidden = isConcealed && owner == binding.pid && Self.verifiedHiddenReturn(
      source.observation, binding: binding, selected: restored.frame, windows: restored.state.windows,
      boundary: environment.boundary, display: environment.displayFrame)
    return (environment, hidden)
  }

  /// Only the original offscreen icon qualifies. A clipped icon, a visible
  /// copy or a different window of the same process still needs exact return.
  static func verifiedHiddenReturn(_ source: RawSourceItemObservation, binding: StatusWindowBinding,
    selected: ItemFrame, windows: [StatusWindowState], boundary: ItemFrame, display: ItemFrame) -> Bool {
    guard source.role == kAXMenuBarItemRole as String, source.isOnscreen == false,
      source.statusWindowIdentifier == binding.id, source.processIdentifier == binding.pid,
      source.bundleIdentifier == binding.bundle,
      let original = source.frame, original.isUsable, display.isUsable, original.maxX <= display.minX,
      let window = windows.first(where: { $0.windowIdentifier == binding.id }),
      window.processIdentifier == binding.pid, window.frame.y == display.y, window.frame.maxX <= display.minX,
      original.y < window.frame.maxY, original.maxY > window.frame.y,
      selected.maxX <= display.minX, selectedReturnFrameMatches(selected, window: window.frame),
      hiddenSide(selected, boundary: boundary) == true, hiddenSide(window.frame, boundary: boundary) == true
    else { return false }
    return !windows.contains {
      $0.processIdentifier == binding.pid && ($0.isOnscreen ||
        ($0.windowIdentifier != binding.id && selectedReturnFrameMatches(selected, window: $0.frame)))
    }
  }

  static func readSelectedRestoration<State: Equatable>(readState: () throws -> State,
    rebindSelected: (State) async throws -> ItemFrame, onStateChanged: () -> Void = {})
    async throws -> (state: State, frame: ItemFrame) {
    let before = try readState()
    let frame = try await rebindSelected(before)
    try Task.checkCancellation()
    guard frame.isUsable else { throw NativeMenuActionError.inventoryUnavailable }
    guard try readState() == before else {
      onStateChanged()
      throw NativeMenuActionError.inventoryUnavailable
    }
    return (before, frame)
  }

  static func moveSelectedReturn<Geometry: Equatable & Sendable>(from expected: Geometry,
    waitForIdle: () async throws -> Void, revalidate: () async throws -> Geometry,
    interruptedByDisplay: () -> Bool, move: () async throws -> Void) async throws {
    try await waitForIdle()
    guard try await revalidate() == expected else { throw NativeMenuActionError.inventoryUnavailable }
    do { try await move() }
    catch is CancellationError where !Task.isCancelled && interruptedByDisplay() {
      // Changing displays cancels the relay while leaving the return pending.
      // Let the dismissal watcher retry with fresh bindings on the new row.
      throw NativeMenuActionError.inventoryUnavailable
    }
  }

  static func selectedReturnFrameMatches(_ selected: ItemFrame, window: ItemFrame) -> Bool {
    selected.isUsable && window.isUsable
      && selected.x < window.maxX && selected.maxX > window.x
      && selected.y < window.maxY && selected.maxY > window.y
  }

  static func windowsInGap(from left: ItemFrame, to right: ItemFrame, windows: [StatusWindow]) -> [StatusWindow] {
    windows.filter { window in
      let frame = window.frame
      return frame.isUsable && frame.minX >= left.maxX && frame.maxX <= right.minX
        && frame.y < min(left.maxY, right.maxY) && frame.maxY > max(left.y, right.y)
        && frame.height <= 2 * max(left.height, right.height)
    }.sorted { $0.frame.minX < $1.frame.minX }
  }

  static func returnObstacles(source: ItemFrame, right: ItemFrame, windows: [StatusWindow],
    hasLeft: Bool) throws -> [StatusWindow] {
    let between = windowsInGap(from: source, to: right, windows: windows)
    guard !hasLeft, let next = between.first?.frame else { return between }
    // A detached window can belong to another aligned display. Treat
    // touching windows and a repeated gap as evidence of a shared row.
    let gap = next.minX - source.maxX
    let following = between.dropFirst().first?.frame ?? right
    guard gap > 2, abs(gap - (following.minX - next.maxX)) > 2 else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    return []
  }

  // Check again on the snapshot used for the press. The left
  // neighbor may have moved during the idle or AX wait. An unbound
  // window can veto a drop but never becomes an event destination.
  static func returnEdgeIsClear(destination: ItemFrame, afterLeft: Bool, reserved: Set<UInt32>,
    remaining: Set<UInt32>, originalRow: Set<StatusWindowBinding>, windows: [StatusWindow]) -> Bool {
    guard !reserved.isEmpty else { return true }
    let live = windows.filter { reserved.contains($0.binding.id) }
    guard Set(live.map(\.binding.id)) == remaining else { return false }
    // A window can be recreated while AX is unavailable. Losing its ID
    // does not free the slot if a new offscreen window would now precede
    // the drop. Keep waiting for a clear edge without targeting that window.
    if remaining != reserved {
      let edge = afterLeft ? destination.maxX : destination.minX
      guard !windows.contains(where: {
        !$0.isOnscreen && $0.frame.minX < edge && isStatusWindowOnRow($0.frame, row: destination)
          && !originalRow.contains($0.binding)
      }) else { return false }
    }
    return live.allSatisfy {
      afterLeft && destination.maxX <= $0.frame.minX
        && destination.y < $0.frame.maxY && destination.maxY > $0.frame.y
    }
  }

  static func restorationAnchor(source: StatusWindowBinding, preferred: StatusWindowBinding,
    boundary: StatusWindowBinding?, current: [StatusWindowBinding],
    preferredIsHidden: Bool = true, preferAlternate: Bool = false, alternate: StatusWindowBinding? = nil,
    alternateIsInSection: (StatusWindowBinding) throws -> Bool = { _ in false }) throws -> StatusWindowBinding? {
    let sources = current.filter { $0.id == source.id }
    guard !sources.isEmpty else { return nil }
    guard sources == [source] else { throw NativeMenuActionError.inventoryUnavailable }
    let preferredMatches = current.filter { $0.id == preferred.id }
    guard preferredMatches.isEmpty || preferredMatches == [preferred] else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    let canUsePreferred = preferredIsHidden && !preferredMatches.isEmpty
    if canUsePreferred && !preferAlternate { return preferred }
    if let alternate, current.only(where: { $0.id == alternate.id }) == alternate,
      try alternateIsInSection(alternate) { return alternate }
    if canUsePreferred { return preferred }
    guard let boundary, current.only(where: { $0.id == boundary.id }) == boundary else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    return boundary
  }

  static func restorationVerified(source: ItemFrame, destination: ItemFrame,
    boundary: ItemFrame?, originalGap: Double?, afterDestination: Bool = false) -> Bool {
    guard source.isUsable, destination.isUsable,
      source.y < destination.maxY, source.maxY > destination.y else { return false }
    if let boundary, hiddenSide(source, boundary: boundary) != true { return false }
    if let originalGap {
      if afterDestination {
        return abs(source.minX - destination.maxX - originalGap) <= 2
          && source.minX > destination.minX
      }
      return abs(destination.minX - source.maxX - originalGap) <= 2
        && source.minX < destination.minX
    }
    return source.maxX <= destination.minX + 2
  }

  static func retrySelectedReturn(isPending: () -> Bool,
    restore: () async throws -> Void,
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws {
    while isPending() {
      try Task.checkCancellation()
      do {
        try await restore()
        try Task.checkCancellation()
        guard !isPending() else { throw NativeMenuActionError.inventoryUnavailable }
      } catch where shouldRetrySelectedReturn(after: error) {
        try await sleep(.seconds(3))
      }
    }
  }

  static func shouldRetrySelectedReturn(after error: Error) -> Bool {
    guard let error = error as? NativeMenuActionError else { return false }
    return [.inventoryUnavailable, .inputNotIdle, .inputInterrupted, .placementInterrupted].contains(error)
  }

  private func restorationBindings() throws -> [StatusWindowBinding] {
    guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    let status = Int(CGWindowLevelForKey(.statusWindow))
    return try windows.compactMap { window in
      guard let layer = window.windowLayer else { throw NativeMenuActionError.inventoryUnavailable }
      guard layer == status else { return nil }
      guard let id = window.windowID, let pid = window.windowPID else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      return StatusWindowBinding(id: id, pid: pid,
        bundle: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }
  }

  /// Read back one status window, including an offscreen one, for the native movement check.
  func statusWindowGeometry(for item: RawSourceItemObservation) -> (id: UInt32, frame: ItemFrame)? {
    Self.matchingStatusWindow(for: item, in: statusWindows()).map { ($0.binding.id, $0.frame) }
  }

  /// Use the same fresh status-window snapshot for every icon in this refresh.
  func proxyCaptureWindows(for dropdownItems: some Sequence<ClassifiedSourceItem>,
    readWindows: (() -> [StatusWindow])? = nil) -> [(key: String, window: StatusWindow)] {
    let candidates = dropdownItems.filter { $0.observation.isOnscreen == true }
    guard !candidates.isEmpty else { return [] }
    let windows = readWindows?() ?? Self.readStatusWindows(owners: Set(candidates.lazy.map(\.observation.processIdentifier)))
    let byOwner = Dictionary(grouping: windows, by: \.binding.pid)
    return candidates.compactMap { item in
      let observation = item.observation
      guard let key = item.identity.persistentKey,
        let window = Self.boundStatusWindow(for: observation,
          in: byOwner[observation.processIdentifier] ?? [], requiringOnscreen: true)
      else { return nil }
      return (key, window)
    }
  }

  typealias StatusWindow = (binding: StatusWindowBinding, frame: ItemFrame, isOnscreen: Bool)

  @MainActor
  struct ReorderWindowSnapshot {
    let row: [StatusWindow]
    private let byOwner: [Int32: [StatusWindow]]

    init(row: ItemFrame, read: () -> [StatusWindow]) {
      let windows = read()
      self.row = NativeMenuBarController.statusRow(in: windows, on: row)
      byOwner = Dictionary(grouping: windows, by: \.binding.pid)
    }

    var rowBindings: [StatusWindowBinding] { row.map(\.binding) }

    func bindings(for items: [ClassifiedSourceItem], visibleKeys: Set<String>)
      -> [String: StatusWindowBinding]? {
      var result: [String: StatusWindowBinding] = [:]
      var boundWindows = Set<UInt32>()
      for item in items {
        let source = item.observation
        guard let key = item.identity.persistentKey, result[key] == nil,
          let match = NativeMenuBarController.boundStatusWindow(for: source,
            in: byOwner[source.processIdentifier] ?? [], requiringOnscreen: visibleKeys.contains(key)),
          match.binding.id != 0, boundWindows.insert(match.binding.id).inserted else { return nil }
        result[key] = match.binding
      }
      return result
    }
  }

  /// Resolve ambiguity before checking the saved binding. A matching ID alone is insufficient.
  private static func boundStatusWindow(for item: RawSourceItemObservation, in windows: [StatusWindow],
    requiringOnscreen: Bool) -> StatusWindow? {
    guard let window = matchingStatusWindow(for: item, in: windows, requiringOnscreen: requiringOnscreen),
      item.statusWindowIdentifier.map({ $0 == window.binding.id }) ?? true else { return nil }
    return window
  }

  nonisolated static func matchingStatusWindow(for item: RawSourceItemObservation, in windows: [StatusWindow],
    requiringOnscreen: Bool = false) -> StatusWindow? {
    let match = item.matchingWindowIndex(in: windows.indices) { i in
      (windows[i].binding.pid, windows[i].frame, windows[i].isOnscreen)
    }
    guard let index = match.index, windows[index].binding.bundle == item.bundleIdentifier,
      !requiringOnscreen || windows[index].isOnscreen else { return nil }
    return windows[index]
  }

  /// Only for icon activation. The complete pair must also pass the owner
  /// and display checks before dispatch or temporary promotion.
  nonisolated static func matchingActionWindow(for item: RawSourceItemObservation,
    in windows: [StatusWindow]) -> StatusWindow? {
    guard let id = item.overlappingWindowIdentifier else { return matchingStatusWindow(for: item, in: windows) }
    return windows.only { $0.binding.id == id && $0.binding.pid == item.processIdentifier
      && $0.binding.bundle == item.bundleIdentifier && !$0.isOnscreen }
  }

  private func statusWindow(for item: RawSourceItemObservation,
    requiringOnscreen: Bool = false, in snapshot: [StatusWindow]? = nil) throws -> StatusWindowBinding {
    guard let frame = item.frame, frame.isUsable else {
      throw MenuBarFailure(L("Item geometry is unavailable."), reason: .sourceWindowUnavailable)
    }
    let windows = snapshot ?? Self.readStatusWindows(owners: [item.processIdentifier])
    guard let match = Self.boundStatusWindow(for: item, in: windows, requiringOnscreen: requiringOnscreen) else {
      let candidates = windows.filter { $0.binding.pid == item.processIdentifier }.map { String(describing: $0.frame) }
      nativeLog.notice("no window for \(item.bundleIdentifier ?? "?", privacy: .public) frame=\(String(describing: frame), privacy: .public) candidates=\(candidates.joined(separator: " "), privacy: .public)")
      throw MenuBarFailure(L("This item's native window cannot be identified safely. Other hidden items remain hidden."), reason: .sourceWindowUnavailable)
    }
    return match.binding
  }

  private func statusWindows() -> [StatusWindow] { Self.readStatusWindows() }

  nonisolated static func readStatusWindows(owners: Set<Int32>? = nil, id: UInt32? = nil) -> [StatusWindow] {
    // .optionIncludingWindow can omit the expanded separator even when its
    // ID is still valid. Keep the same layer and owner checks for both reads.
    let info = id.map { WindowMetadata.descriptions(ids: [$0]) }
      ?? (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] ?? [])
    let status = Int(CGWindowLevelForKey(.statusWindow))
    var bundles: [Int32: String] = [:]
    return info.compactMap { window in
      guard window.windowLayer == status, let pid = window.windowPID, owners?.contains(pid) != false,
        let id = window.windowID, let rect = window.windowBounds, let visible = window.windowIsOnscreen,
        ItemFrame(rect).isUsable else { return nil }
      if bundles[pid] == nil { bundles[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
      return (StatusWindowBinding(id: id, pid: pid, bundle: bundles[pid]), ItemFrame(rect), visible)
    }
  }

  private func statusWindowFrame(_ binding: StatusWindowBinding, in snapshot: [StatusWindow]? = nil) throws -> ItemFrame {
    guard NSRunningApplication(processIdentifier: binding.pid)?.bundleIdentifier == binding.bundle,
      let window = (snapshot ?? Self.readStatusWindows(id: binding.id)).only(where: { $0.binding == binding }) else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    return window.frame
  }

  private func targetedEvent(_ type: NSEvent.EventType, at point: CGPoint,
    window: StatusWindowBinding, sourcePID: Int32) throws -> CGEvent {
    // NSEvent's public windowNumber constructor preserves the intended native
    // window during CGEvent conversion, including when that window is offscreen.
    guard let event = NSEvent.mouseEvent(with: type, location: point,
      modifierFlags: type == .leftMouseDown ? .command : [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(window.id),
      context: nil, eventNumber: 1, clickCount: 1,
      pressure: type == .leftMouseDown ? 1 : 0)?.cgEvent else {
      throw MenuBarFailure(L("macOS could not create a pointer event."))
    }
    event.location = point
    event.flags = type == .leftMouseDown ? [.maskCommand] : []
    event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(sourcePID))
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
    return event
  }

  /// WindowServer can clamp an offscreen event to a nearer display than
  /// the AX row. Never redirect the event or claim an ambiguous edge.
  static func targetedPointerPosition(at point: CGPoint, displays: [CGRect]) -> CGPoint? {
    guard point.x.isFinite, point.y.isFinite else { return nil }
    var closest: CGPoint?
    var distance = CGFloat.infinity
    for display in displays {
      guard display.width >= 1, display.height >= 1, display.minX.isFinite, display.minY.isFinite,
        display.maxX.isFinite, display.maxY.isFinite else { return nil }
      let candidate = CGPoint(x: min(max(point.x, display.minX), display.maxX - 1),
        y: min(max(point.y, display.minY), display.maxY - 1))
      let delta = hypot(candidate.x - point.x, candidate.y - point.y)
      if delta < distance {
        closest = candidate
        distance = delta
      } else if delta == distance, candidate != closest {
        closest = nil
      }
    }
    return closest
  }

  // With a wider monitor above the menu bar, the nearest point can be on
  // that monitor while WindowServer clamps horizontally on the active row.
  // Accept that edge only for a left-offscreen target on a unique display.
  static func targetedRowEdge(at point: CGPoint, on display: ItemFrame, displays: [CGRect]) -> CGPoint? {
    let rows = displays.filter { point.y >= $0.minY && point.y < $0.maxY }
    guard display.isUsable, point.x.isFinite, point.x < display.minX, rows.count == 1,
      rows.first == display.rect
    else { return nil }
    return CGPoint(x: display.minX, y: point.y)
  }

  // The lifted window follows the hidden pointer. Leaving its slot can
  // expose a clipped neighbour or slide visible icons past offscreen ones
  // during the hold, invalidating the row just before release.
  static func placementHoldPoint(_ point: CGPoint, source: ItemFrame, row: ItemFrame,
    returningOn display: ItemFrame? = nil) -> CGPoint {
    guard source.isUsable, row.isUsable else { return point }
    if row.contains(source) {
      return CGPoint(x: source.midX.rounded(.down), y: source.midY.rounded(.down))
    }
    // A clipped return has no safe slot. At the left edge the lifted icon
    // can push the expanded divider completely offscreen.
    guard let display, display.isUsable,
      point.x >= display.minX, point.x <= display.minX + source.width,
      point.y >= row.y, point.y <= row.maxY else { return point }
    return CGPoint(x: display.midX.rounded(.down), y: display.midY.rounded(.down))
  }

  static func moveIdlePointer(from expected: CGPoint, to destination: CGPoint,
    position: () -> CGPoint? = { CGEvent(source: nil)?.location },
    idle: () -> Bool = { physicalInputIsIdle(recentMovement: true) },
    warp: (CGPoint) -> CGError = CGWarpMouseCursorPosition) -> Bool {
    guard idle(), position() == expected else { return false }
    return warp(destination) == .success
  }

  // A replacement was admitted only after the previous landing disappeared.
  // An offscreen sibling on another display also breaks that proof.
  private static func verifySingleDragWindow(_ item: RawSourceItemObservation, in windows: [StatusWindow]) throws {
    guard let id = item.statusWindowIdentifier, let bundle = item.bundleIdentifier else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    let source = StatusWindowBinding(id: id, pid: item.processIdentifier, bundle: bundle)
    guard windows.only(where: { $0.binding.id == id })?.binding == source,
      !hasConflictingDragWindow(source, key: bundle, live: windows, requireSingleWindow: true)
    else { throw NativeMenuActionError.inventoryUnavailable }
  }

  // The plain bundle key identifies one item across processes. A second
  // process on another row cannot be a mirror. After an AX gap even a
  // second window of the original process invalidates the recovered binding.
  static func hasConflictingDragWindow(_ source: StatusWindowBinding, key: String?,
    live: [StatusWindow], requireSingleWindow: Bool) -> Bool {
    live.contains { window in
      let peer = window.binding
      if peer.pid == source.pid { return requireSingleWindow && peer.id != source.id }
      return source.bundle != nil && key == source.bundle && peer.bundle == source.bundle
    }
  }

  static func recheckPromotion(_ source: RawSourceItemObservation, row: [StatusWindow], safeFrame: ItemFrame,
    readFrame: () async throws -> ItemFrame, readWindows: () throws -> [StatusWindow]) async throws -> [StatusWindow] {
    let frame = try await readFrame()
    try Task.checkCancellation()
    guard frame.isUsable, frame == source.frame,
      let selected = matchingActionWindow(for: source, in: row),
      selected.binding.id == source.actionWindowIdentifier else { throw NativeMenuActionError.inventoryUnavailable }
    let windows = try readWindows()
    let current = statusRow(in: windows, on: safeFrame)
    guard sameStatusRow(row, current) else { throw NativeMenuActionError.inventoryUnavailable }
    return windows
  }

  /// Both rows are sorted by window ID, independent of WindowServer enumeration order.
  private static func sameStatusRow(_ before: [StatusWindow], _ after: [StatusWindow]) -> Bool {
    before.elementsEqual(after) {
      $0.binding == $1.binding && $0.frame == $1.frame && $0.isOnscreen == $1.isOnscreen
    }
  }

  /// AX can report one item while a different display gains a window.
  /// Compare raw status windows on both sides of the scan so a stable
  /// offscreen copy or panel doesn't need to be identified as a mirror.
  static func promotionSourceStillMatches(_ source: StatusWindowBinding, item: ClassifiedSourceItem,
    before: [StatusWindow], live: [StatusWindow], usingActionBinding: Bool = false) -> Bool {
    func owned(_ windows: [StatusWindow]) -> [StatusWindow] {
      windows.filter { $0.binding.pid == source.pid }.sorted { $0.binding.id < $1.binding.id }
    }
    // A later unique overlap cannot repair an ambiguous AX sample.
    let id = usingActionBinding ? item.observation.actionWindowIdentifier : item.observation.statusWindowIdentifier
    guard let key = item.identity.persistentKey, id == source.id,
      item.observation.processIdentifier == source.pid, item.observation.bundleIdentifier == source.bundle,
      !hasConflictingDragWindow(source, key: key, live: before, requireSingleWindow: false),
      !hasConflictingDragWindow(source, key: key, live: live, requireSingleWindow: false),
      live.contains(where: { $0.binding == source }) else { return false }
    return sameStatusRow(owned(before), owned(live))
  }

  /// Lifting the source can slide neighbours horizontally. It cannot change
  /// their order, owners, size or visibility, or replace the source.
  static func dragRowMatches(_ before: [StatusWindow], live: [StatusWindow], row: ItemFrame,
    source: StatusWindowBinding, pressing: Bool, anchor: StatusWindowBinding, frame: ItemFrame) -> Bool {
    func ordered(_ windows: [StatusWindow]) -> [StatusWindow] {
      windows.filter { isStatusWindowOnRow($0.frame, row: row) && (pressing || $0.binding != source) }
        .sorted { ($0.frame.x, $0.binding.id) < ($1.frame.x, $1.binding.id) }
    }
    guard Set(live.map(\.binding.id)).count == live.count,
      live.contains(where: { $0.binding == source }),
      isStatusWindowOnRow(frame, row: row),
      live.contains(where: { $0.binding == anchor && $0.frame == frame }) else { return false }
    return ordered(before).elementsEqual(ordered(live)) {
      $0.binding == $1.binding && $0.isOnscreen == $1.isOnscreen
        && $0.frame.hasSameSizeAndRow(as: $1.frame) && (!pressing || $0.frame.x == $1.frame.x)
    }
  }

  private func moveTargeted(source: StatusWindowBinding, anchor: StatusWindowBinding,
    fallback: StatusWindowBinding, token: Int, rightEdgeInHiddenSection: Bool? = nil,
    reordering: Bool = false, hiding: StableTarget? = nil, requireSingleWindow: Bool = false,
    offscreenReturn: (StableTarget, ItemFrame)? = nil,
    validatePromotion: (([StatusWindow]) -> Bool)? = nil,
    allowPress: @escaping () -> Bool = { true },
    alreadyRestored: (([StatusWindow]) throws -> Bool)? = nil) async throws {
    try checkOperation(token)
    try requireIdleInput()
    // Never carry a snapshot across a suspension or an event delivery.
    let windows = statusWindows()
    if validatePromotion?(windows) == false { throw NativeMenuActionError.inventoryUnavailable }
    // An emergency release may have landed during the idle or AX wait. Check
    // the same row the relay will validate before pressing. The caller still
    // requires two matching reads before clearing the pending return.
    if try alreadyRestored?(windows) == true { return }
    guard allowPress() else { throw NativeMenuActionError.inputNotIdle }
    let original = try statusWindowFrame(source, in: windows)
    let displays = Self.displayBounds
    if let (target, origin) = offscreenReturn {
      if requireSingleWindow { try Self.verifySingleDragWindow(target.item.observation, in: windows) }
      guard original == origin,
        Self.offscreenReturnStillMatches(target.item, boundary: target.environment.boundary,
          verified: target.snapshot.statusWindows, live: windows, displays: displays),
        Self.returnDestinationStillMatches(target.row, live: windows, row: target.environment.safeFrame)
      else { throw NativeMenuActionError.inventoryUnavailable }
    }
    let destination = try statusWindowFrame(anchor, in: windows)
    let recovery = try statusWindowFrame(fallback, in: windows)
    guard let origin = CGEvent(source: nil)?.location else {
      throw MenuBarFailure(L("macOS could not create a pointer event."))
    }
    let downPoint = original.center
    let down = try targetedEvent(.leftMouseDown, at: downPoint, window: source, sourcePID: source.pid)
    let afterAnchor = rightEdgeInHiddenSection != nil
    let recoveryUp = try targetedEvent(.leftMouseUp,
      at: CGPoint(x: afterAnchor && fallback == anchor ? recovery.maxX - 1 : recovery.minX, y: recovery.midY),
      window: fallback, sourcePID: source.pid)
    // A cancelled drag still needs a release even if the fallback disappears.
    let sourceUp = try targetedEvent(.leftMouseUp, at: downPoint, window: source, sourcePID: source.pid)
    guard let initial = environment(), Self.isStatusWindowOnRow(original, row: initial.safeFrame)
    else { throw NativeMenuActionError.inventoryUnavailable }
    if let hiding {
      guard initial == hiding.environment, Self.hideSourceStillMatches(source, verifiedRow: hiding.row,
        live: windows, row: initial.safeFrame) else { throw NativeMenuActionError.inventoryUnavailable }
    }
    func stillMatches(_ controller: NativeMenuBarController, _ window: StatusWindowBinding,
      frame: ItemFrame, pressing: Bool = false) -> Bool {
      let live = controller.statusWindows()
      if pressing, validatePromotion?(live) == false { return false }
      if pressing, let target = hiding ?? offscreenReturn?.0,
        Self.hasConflictingDragWindow(source, key: target.item.identity.persistentKey,
          live: live, requireSingleWindow: requireSingleWindow) { return false }
      guard let now = controller.environment(), now.sameControls(as: initial),
        Self.dragRowMatches(windows, live: live, row: initial.safeFrame, source: source,
          pressing: pressing, anchor: window, frame: frame)
      else { return false }
      if pressing, let (target, _) = offscreenReturn {
        return Self.offscreenReturnStillMatches(target.item, boundary: initial.boundary,
          verified: target.snapshot.statusWindows, live: live, displays: displays)
      }
      let prior = window == anchor ? destination : recovery
      return Self.hiddenSide(frame, boundary: now.boundary) == Self.hiddenSide(prior, boundary: initial.boundary)
    }
    func expectedPointer(at point: CGPoint) throws -> (nearest: CGPoint, rowEdge: CGPoint?) {
      guard displays.count == NSScreen.screens.count,
        let target = Self.targetedPointerPosition(at: point, displays: displays) else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      return (target, Self.targetedRowEdge(at: point, on: initial.displayFrame, displays: displays))
    }
    // Lifting a visible source away from the row can pull a clipped neighbour
    // onscreen and invalidate the drop before mouse-up, even on a compact row.
    let returning = alreadyRestored != nil && isConcealed
    let pointer = reordering || hiding != nil || source == initial.boundaryWindow || returning
      ? Self.placementHoldPoint(origin, source: original, row: initial.safeFrame,
        returningOn: returning ? initial.displayFrame : nil)
      : origin
    hideCursor()
    var parked = false
    defer {
      releasePointer()
      if parked { _ = Self.moveIdlePointer(from: pointer, to: origin) }
      showCursor()
    }
    if pointer != origin {
      guard Self.moveIdlePointer(from: origin, to: pointer) else { throw NativeMenuActionError.inputInterrupted }
      parked = true
    }
    try await sendTargeted(down, pid: source.pid, token: token, from: pointer,
      to: expectedPointer(at: downPoint), validate: {
        stillMatches(self, anchor, frame: destination, pressing: true) && allowPress()
      },
      onPosting: {
        self.targetedDragRevision &+= 1
        self.pendingRelease = recoveryUp
        self.pendingDrag = PendingDrag(pid: source.pid, sourceRelease: sourceUp,
          fallbackIsCurrent: { stillMatches($0, fallback, frame: recovery) })
      })
    // ponytail: forwarding is not app processing; zero dwell loses reorders.
    // Keep the macOS 15-tested 50 ms until a processing acknowledgment exists.
    try await pause(0.05, token: token)
    guard let current = CGEvent(source: nil)?.location, Self.near(current, pointer) else {
      throw NativeMenuActionError.inputInterrupted
    }
    try requireIdleInput(checkingPointer: false)
    // Either edge can shift during the dwell. Validate again when the relay
    // actually posts the event, after its asynchronous marker round trip.
    let releaseFrame = try statusWindowFrame(anchor)
    if let rightEdgeInHiddenSection {
      let currentEnvironment = try checkedEnvironment(allowingExpanded: true)
      guard currentEnvironment.displayFrame == initial.displayFrame,
        Self.hiddenSide(releaseFrame, boundary: currentEnvironment.boundary) == rightEdgeInHiddenSection else {
        throw NativeMenuActionError.inventoryUnavailable
      }
    }
    let endPoint = CGPoint(x: afterAnchor ? releaseFrame.maxX - 1 : releaseFrame.minX, y: releaseFrame.midY)
    let up = try targetedEvent(.leftMouseUp, at: endPoint, window: anchor, sourcePID: source.pid)
    try await sendTargeted(up, pid: source.pid, token: token, from: pointer,
      to: expectedPointer(at: endPoint), validate: { stillMatches(self, anchor, frame: releaseFrame) },
      onPosting: { self.pendingDrag?.sessionReleasePosted = true }, onDelivered: {
        self.pendingRelease = nil
        self.pendingDrag = nil
      })
    try checkOperation(token)
  }

  // Restore in the delivery callback. Waiting for the relay's next poll lets
  // the user's next mouse delta start at the status item instead of the origin.
  static func withTargetedPointer(from origin: CGPoint, to target: CGPoint,
    rowEdge: CGPoint? = nil,
    position: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location },
    idle: @escaping () -> Bool = { physicalInputIsIdle(recentMovement: true) },
    warp: @escaping (CGPoint) -> CGError = CGWarpMouseCursorPosition,
    send: @MainActor (_ posting: @escaping () -> Bool, _ delivered: @escaping () -> Void) async throws -> Void
  ) async throws {
    var posted = false
    func restore() {
      guard posted else { return }
      guard idle() else { posted = false; return }
      guard let current = position() else { return }
      guard near(current, target) || rowEdge.map({ near(current, $0) }) == true else {
        // WindowServer can still report the origin at delivery. Any other
        // position belongs to the user, even if they later cross the target.
        if !near(current, origin) { posted = false }
        return
      }
      if warp(origin) == .success { posted = false }
    }
    // Cover a cancelled relay or a position update that lagged delivery.
    defer { restore() }
    try await send({
      guard idle(), let current = position(), near(current, origin) else { return false }
      posted = true
      return true
    }, restore)
  }

  private func sendTargeted(_ event: CGEvent, pid: Int32, token: Int,
    from origin: CGPoint, to target: (nearest: CGPoint, rowEdge: CGPoint?),
    validate: @escaping () -> Bool,
    onPosting: (() -> Void)? = nil, onDelivered: (() -> Void)? = nil) async throws {
    try await Self.withTargetedPointer(from: origin, to: target.nearest, rowEdge: target.rowEdge) { posting, delivered in
      var stale = false
      let relay = TargetedMenuBarEventRelay(event: event, pid: pid, onPosting: {
        guard token == self.generation, validate() else { stale = true; return false }
        guard posting() else { return false }
        onPosting?()
        return true
      }, onDelivered: {
        onDelivered?()
        delivered()
      })
      activeEventRelay = relay
      defer { if activeEventRelay === relay { activeEventRelay = nil } }
      do { try await relay.send() }
      catch where stale { throw NativeMenuActionError.inventoryUnavailable }
    }
  }

  /// On a rightward move the last crossed item can still be sliding left
  /// after the anchor has settled. Overlap only defers the mandatory scan.
  static func reorderIsAnimating(source: StatusWindowBinding, anchor: StatusWindowBinding,
    crossed: StatusWindowBinding? = nil, windows: [WindowMetadata]) -> Bool {
    guard windows.count == (crossed == nil ? 2 : 3),
      let moved = windows.first(where: { $0.id == source.id && $0.pid == source.pid }),
      let adjacent = windows.first(where: { $0.id == anchor.id && $0.pid == anchor.pid }),
      moved.isVisible, adjacent.isVisible else { return false }
    if moved.frame.intersects(adjacent.frame) { return true }
    guard let crossed, let neighbour = windows.first(where: { $0.id == crossed.id && $0.pid == crossed.pid }),
      neighbour.isVisible else { return false }
    return moved.frame.intersects(neighbour.frame)
  }

  /// Reorder visible sources without revealing or moving anything in the hidden section.
  func reorderMenuBarItems(_ ordered: [ClassifiedSourceItem],
    allowing moves: MenuBarMoves = .savedOrder) async throws {
    guard ordered.count > 1 else { return }
    guard !isBusy, pendingActivation == nil else {
      throw MenuBarFailure(L("Finish the current item interaction before changing item order."))
    }
    var failure: MenuBarFailure {
      MenuBarFailure(L("The menu-bar items changed or are not safely visible. Refresh, then retry their order."))
    }
    let keys = ordered.compactMap(\.identity.persistentKey)
    guard keys.count == ordered.count, Set(keys).count == keys.count,
      ordered.allSatisfy({ item in
        guard let bundle = item.observation.bundleIdentifier else { return false }
        return !bundle.hasPrefix("com.apple.") && bundle != Bundle.main.bundleIdentifier
          && item.observation.processIdentifier != ProcessInfo.processInfo.processIdentifier
          && item.identity.status != .ambiguous && item.identity.provisionalKey != nil
          && item.manageability != .protected
      }) else { throw failure }
    let wasConcealed = isConcealed
    let boundaryWasVisible = separator?.isVisible == true
    defer {
      if !boundaryWasVisible && !isConcealed, let separator {
        Self.setVisiblePreservingPosition(separator, visible: false)
      }
    }
    if !wasConcealed && !boundaryWasVisible { try await prepareLayout(keepingVisible: Set(keys)) }
    isBusy = true
    defer { releasePointer(); isBusy = false }
    let token = generation
    try await waitForIdleInput(token: token)

    let movement = InventoryRecheck.movement(excluding: Set(ordered.map { $0.observation.processIdentifier }))
    var recheck: InventoryRecheck? = movement
    func readOrder(deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(3))) async throws -> (items: [ClassifiedSourceItem], visible: [ClassifiedSourceItem],
      environment: MenuBarEnvironment, rowBindings: [StatusWindowBinding], bindings: [String: StatusWindowBinding]) {
      for _ in 0..<4 {
        guard ContinuousClock.now < deadline else { throw NativeMenuActionError.inventoryUnavailable }
        let beforeEnvironment = try checkedEnvironment(allowingExpanded: true)
        let before = Self.statusRow(in: statusWindows(), on: beforeEnvironment.safeFrame)
        let snapshot = try await freshInventory(token: token, deadline: deadline,
          recheck: recheck, onRecheck: { recheck = nil })
        let environment = try checkedEnvironment(allowingExpanded: true)
        let after = ReorderWindowSnapshot(row: environment.safeFrame, read: statusWindows)
        guard environment == beforeEnvironment, Self.sameStatusRow(before, after.row) else { try await pause(0.02, token: token); continue }
        let byKey = Dictionary(grouping: snapshot.items.indices) { snapshot.items[$0].identity.persistentKey }
        let current = try ordered.map { original in
          guard let indices = byKey[original.identity.persistentKey], indices.count == 1 else { throw failure }
          let item = snapshot.items[indices[0]]
          guard Self.preservesSourceIdentity(original: original, current: item),
            item.observation.bundleIdentifier == original.observation.bundleIdentifier,
            item.identity.status != .ambiguous, item.identity.provisionalKey != nil,
            item.manageability != .protected else { throw failure }
          return item
        }
        guard let visibleKeys = Self.visibleMenuBarOrderKeys(current, boundary: environment.boundary,
          safeFrame: environment.safeFrame, displayFrame: environment.displayFrame,
          occlusionFrame: environment.occlusionFrame) else { throw failure }
        let visible = current.filter { visibleKeys.contains($0.identity.persistentKey!) }
          .sorted { $0.observation.frame!.minX < $1.observation.frame!.minX }
        guard let bindings = after.bindings(for: current, visibleKeys: visibleKeys) else { throw failure }
        return (current, visible, environment, after.rowBindings, bindings)
      }
      throw NativeMenuActionError.inventoryUnavailable
    }

    var current = try await readOrder()
    let visibleKeys = Set(current.visible.compactMap(\.identity.persistentKey))
    let desired = keys.filter { visibleKeys.contains($0) }
    guard desired.count > 1 else { return }
    let before = current.environment
    let bindings = current.bindings
    let windowBindings = current.rowBindings
    func requireUnchangedRow(_ environment: MenuBarEnvironment, rowBindings: [StatusWindowBinding],
      bindings currentBindings: [String: StatusWindowBinding]?) throws {
      guard isConcealed == wasConcealed, environment.sameControls(as: before),
        environment.boundary == before.boundary,
        Set(current.visible.compactMap(\.identity.persistentKey)) == visibleKeys,
        rowBindings == windowBindings, currentBindings == bindings else { throw failure }
    }

    for _ in 0..<desired.count {
      let currentKeys = current.visible.compactMap(\.identity.persistentKey)
      if currentKeys == desired { return }
      guard let move = Self.nextMenuBarOrderMove(desired: desired, current: currentKeys, allowing: moves),
        let source = bindings[move.source], let anchor = bindings[move.anchor] else { throw failure }
      try checkOperation(token)
      let environment = try checkedEnvironment(allowingExpanded: true)
      let fresh = ReorderWindowSnapshot(row: environment.safeFrame, read: statusWindows)
      try requireUnchangedRow(environment, rowBindings: fresh.rowBindings,
        bindings: fresh.bindings(for: current.items, visibleKeys: visibleKeys))
      var expected = currentKeys.filter { $0 != move.source }
      guard let index = expected.firstIndex(of: move.anchor),
        let origin = currentKeys.firstIndex(of: move.source) else { throw failure }
      let crossed = origin < index ? bindings[expected[index - 1]] : nil
      let watched = [source.id, anchor.id] + (crossed.map { [$0.id] } ?? [])
      expected.insert(move.source, at: index)
      try await moveTargeted(source: source, anchor: anchor, fallback: anchor, token: token, reordering: true)
      let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
      // The crossed item can still overlap at 200 ms. Leave at least
      // half of the same deadline for the mandatory full verification.
      let animationLimit = deadline.advanced(by: .milliseconds(crossed == nil ? -300 : -250))
      while ContinuousClock.now < animationLimit,
        let windows = await metadataReader.read(watched, until: animationLimit),
        Self.reorderIsAnimating(source: source, anchor: anchor, crossed: crossed, windows: windows) {
        try await ContinuousClock().sleep(until: min(animationLimit, .now.advanced(by: .milliseconds(20))))
        try checkOperation(token)
      }
      try checkOperation(token)
      var verified = false
      recheck = movement
      repeat {
        current = try await readOrder(deadline: deadline)
        try requireUnchangedRow(current.environment, rowBindings: current.rowBindings, bindings: current.bindings)
        if current.visible.compactMap(\.identity.persistentKey) == expected {
          verified = true
          break
        }
        try await pause(0.02, token: token)
      } while ContinuousClock.now < deadline
      guard verified else {
        throw MenuBarFailure(L("macOS did not accept the saved item order. Keep the pointer still, then retry."))
      }
    }
    throw failure
  }

  /// Leave conclusively clipped sources in place; incomplete geometry is never an omission.
  static func visibleMenuBarOrderKeys(_ items: [ClassifiedSourceItem], boundary: ItemFrame,
    safeFrame: ItemFrame, displayFrame: ItemFrame, occlusionFrame: ItemFrame? = nil) -> Set<String>? {
    var visible = Set<String>()
    for item in items {
      guard let key = item.identity.persistentKey, let frame = item.observation.frame, frame.isUsable,
        frame.y < boundary.maxY, frame.maxY > boundary.y else { return nil }
      if Self.isClipped(item.observation, boundary: boundary, displayFrame: displayFrame,
        occlusionFrame: occlusionFrame) { continue }
      if Self.visibleOnRow(item.observation, boundary: boundary, safeFrame: safeFrame) {
        visible.insert(key)
      } else if !(item.observation.isOnscreen == false && Self.outsideDisplay(frame, display: displayFrame)) {
        return nil
      }
    }
    return visible
  }

  /// Every drop inserts the source immediately before an existing anchor.
  static func nextMenuBarOrderMove(desired: [String], current: [String],
    allowing moves: MenuBarMoves = .savedOrder) -> (source: String, anchor: String)? {
    guard desired.count == current.count,
      let index = desired.indices.first(where: { desired[$0] != current[$0] }) else { return nil }
    let keys = Set(desired)
    guard keys.count == current.count, keys == Set(current) else { return nil }
    if case .savedOrder = moves { return (desired[index], current[index]) }
    let positions = Dictionary(uniqueKeysWithValues: zip(current, current.indices))
    var fixed = desired.filter { !moves.allows($0) }
    guard fixed == current.filter({ !moves.allows($0) }) else { return nil }

    // The suffix is already ordered. A movable key must fall between the
    // last fixed key on its left and the first key of that suffix.
    var right = current.endIndex
    for key in desired.reversed() {
      let position = positions[key]!
      if !moves.allows(key) { fixed.removeLast() }
      else if position >= right || position <= (fixed.last.flatMap { positions[$0] } ?? -1) {
        guard right < current.endIndex else { return nil }
        return (key, current[right])
      }
      right = position
    }
    return nil
  }

  func activate(_ item: ClassifiedSourceItem, activation: Activation) async throws {
    let prepared = try await prepareActivation(item, activation: activation)
    try await activatePrepared(prepared)
  }

  /// Readiness is checked before preparation changes the visible menu bar.
  func waitForActivationReadiness(_ activation: Activation) async throws {
    guard !isBusy else { throw MenuBarFailure(L("Another menu-bar action is in progress.")) }
    let token = generation
    try checkOperation(token)
    try await waitForIdleInput(token: token, checkingPointer: activation.usesMouse)
    try checkOperation(token)
  }

  func move(_ original: ClassifiedSourceItem, toHidden: Bool) async throws {
    guard !isBusy else { throw MenuBarFailure(L("Another menu-bar action is in progress.")) }
    isBusy = true
    var token = generation
    var didReveal = false
    defer { isBusy = false }
    do {
      try await waitForIdleInput(token: token)
      reveal(keepBoundaryVisible: true)
      didReveal = true
      token = generation
      try await pause(0.25, token: token)
      let prepared = try await stableTarget(original, token: token, forPlacement: true)
      let target = prepared.item
      let environment = prepared.environment
      let frame = target.observation.frame!
      try requireIdleInput()
      // Window-addressed hiding verifies its PID/window instead of a pointer hit.
      if !toHidden {
        try await verifyPointerTarget(prepared, token: token)
      } else if try checkedEnvironment() != environment {
        throw MenuBarFailure(L("The menu bar changed before the action. Try again."))
      }
      guard try Self.checkedHiddenSide(frame, boundary: environment.boundary) != toHidden else { return }
      if toHidden {
        let source = try statusWindow(for: target.observation, requiringOnscreen: true)
        try await moveTargeted(source: source, anchor: environment.boundaryWindow,
          fallback: environment.launcherWindow, token: token, hiding: prepared)
      } else {
        let events = try PointerEventSpecification.dragToMenuBar(
          target: target.identity.provisionalKey!, in: prepared.snapshot.items,
          boundaryFrame: environment.boundary, launcherFrame: environment.launcher,
          safeMenuBarFrame: environment.safeFrame)
        guard !events.isEmpty else { return }
        try await post(events, secondary: false, token: token, interruption: .placementInterrupted, target: prepared)
      }
      try await pause(0.25, token: token)
      // In a crowded bar the hidden side can be clipped under the notch.
      let result = try await stableTarget(original, token: token, allowingClipped: toHidden, forPlacement: true)
      guard Self.hiddenSide(result.item.observation.frame!, boundary: result.environment.boundary) == toHidden else {
        throw MenuBarFailure(L("macOS did not move this item to its saved section. Command-drag it to the right of the tray icon, then retry."))
      }
    } catch {
      if (token == generation || !isConcealed),
        didReveal || !isConcealed || (error as? NativeMenuActionError) != .inputNotIdle { reveal() }
      throw error
    }
  }

  private struct StableTarget {
    let item: ClassifiedSourceItem
    let environment: MenuBarEnvironment
    let snapshot: InventorySnapshot
    let row: [StatusWindow]
    let windowsBeforeScan: [StatusWindow]
  }

  private func stableTarget(_ original: ClassifiedSourceItem, token: Int, allowingClipped: Bool = false,
    allowingConcealed: Bool = false, returningMenuBarItem: Bool = false, requireSingleWindow: Bool = false,
    forPlacement: Bool = false, forActivation: Bool = false,
    deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(3)),
    validateInventory: (InventorySnapshot) throws -> Void = { _ in }) async throws
    -> StableTarget
  {
    var recheck: InventoryRecheck? = forPlacement ? .movement(excluding: [original.observation.processIdentifier]) : nil
    for _ in 0..<4 {
      guard ContinuousClock.now < deadline else { throw NativeMenuActionError.inventoryUnavailable }
      let beforeEnvironment = try checkedEnvironment(allowingExpanded: allowingConcealed)
      let windowsBeforeScan = statusWindows()
      let before = Self.statusRow(in: windowsBeforeScan, on: beforeEnvironment.safeFrame)
      let snapshot = try await freshInventory(token: token, deadline: deadline,
        recheck: recheck, onRecheck: { recheck = nil }, activating: forActivation ? original : nil)
      try validateInventory(snapshot)
      let environment = try checkedEnvironment(allowingExpanded: allowingConcealed)
      guard let bundle = original.observation.bundleIdentifier, !bundle.hasPrefix("com.apple."),
        let key = original.identity.persistentKey,
        original.observation.processIdentifier != ProcessInfo.processInfo.processIdentifier
      else { throw MenuBarFailure(L("System items and TrayNook's own items cannot be controlled.")) }
      guard let item = snapshot.items.only(where: { $0.identity.persistentKey == key }),
        Self.preservesSourceIdentity(original: original, current: item),
        item.identity.status != .ambiguous, item.identity.provisionalKey != nil,
        item.manageability != .protected,
        let frame = item.observation.frame, frame.isUsable,
        frame.y < environment.boundary.maxY, frame.maxY > environment.boundary.y
      else {
        throw MenuBarFailure(L("This item is unavailable, ambiguous, or outside the visible menu bar. Reveal it manually and refresh."))
      }
      if returningMenuBarItem {
        guard isConcealed, snapshot.completeness == .complete,
          original.observation.statusWindowIdentifier == item.observation.statusWindowIdentifier,
          Self.isOffscreenReturn(item, boundary: environment.boundary, windows: snapshot.statusWindows)
        else { throw NativeMenuActionError.inventoryUnavailable }
      } else {
        guard environment.safeFrame.contains(frame) || (allowingClipped && Self.isClipped(item.observation,
          boundary: environment.boundary, displayFrame: environment.displayFrame,
          occlusionFrame: environment.occlusionFrame))
          || (allowingConcealed && isConcealed && concealedSourcePIDs[key] == item.observation.processIdentifier
            && Self.hiddenSide(frame, boundary: environment.boundary) == true) else {
          throw MenuBarFailure(L("This item is unavailable, ambiguous, or outside the visible menu bar. Reveal it manually and refresh."))
        }
      }
      // One fresh AX inventory, bracketed by WindowServer observations.
      // Any source-row window/process/geometry/visibility or display change invalidates it.
      // No inventory is cached across actions; AX identity is rebound at delivery.
      let windowsAfterScan = statusWindows()
      if requireSingleWindow {
        try Self.verifySingleDragWindow(item.observation, in: windowsBeforeScan)
        try Self.verifySingleDragWindow(item.observation, in: windowsAfterScan)
      }
      let after = Self.statusRow(in: windowsAfterScan, on: environment.safeFrame)
      if environment == beforeEnvironment, Self.sameStatusRow(before, after) {
        if snapshot.layoutReadiness == .unavailable {
          guard forActivation else { throw NativeMenuActionError.inventoryUnavailable }
          if isConcealed {
            guard Self.hiddenTimeoutsMatch(snapshot, boundary: environment.boundary,
              before: windowsBeforeScan, after: windowsAfterScan) else { throw NativeMenuActionError.inventoryUnavailable }
          } else {
            guard environment.safeFrame.contains(frame), item.observation.isOnscreen == true,
              let match = Self.matchingStatusWindow(for: item.observation, in: after, requiringOnscreen: true),
              match.binding.id == item.observation.statusWindowIdentifier else { throw NativeMenuActionError.inventoryUnavailable }
          }
        }
        return StableTarget(item: item, environment: environment, snapshot: snapshot,
          row: after, windowsBeforeScan: windowsBeforeScan)
      }
      try await pause(0.02, token: token)
    }
    throw NativeMenuActionError.inventoryUnavailable
  }

  static func hiddenTimeoutsMatch(_ snapshot: InventorySnapshot, boundary: ItemFrame,
    before: [StatusWindow], after: [StatusWindow]) -> Bool {
    guard let failures = snapshot.timedOutOwners, let windows = snapshot.statusWindows else { return false }
    for failure in failures {
      let pid = failure.processIdentifier
      let owned = windows.filter { $0.processIdentifier == pid }
      // Only a protected placeholder verified by coversTimeouts represents
      // a visible owner. Hidden copies can all carry stale visibility bits.
      if snapshot.items.contains(where: {
        $0.observation.processIdentifier == pid && $0.observation.role == "UnverifiedStatusWindow"
      }) { continue }
      guard owned.only(where: { hiddenSide($0.frame, boundary: boundary) == true }) != nil else { return false }
      let expected: [StatusWindow] = owned.sorted { $0.windowIdentifier < $1.windowIdentifier }.map {
        (StatusWindowBinding(id: $0.windowIdentifier, pid: pid, bundle: failure.bundleIdentifier), $0.frame, $0.isOnscreen)
      }
      for sample in [before, after] {
        let live = sample.filter { $0.binding.pid == pid || $0.binding.bundle == failure.bundleIdentifier }
          .sorted { $0.binding.id < $1.binding.id }
        guard sameStatusRow(expected, live) else { return false }
      }
    }
    return true
  }

  private static func statusRow(in windows: [StatusWindow], on row: ItemFrame, visibleOnly: Bool = false) -> [StatusWindow] {
    windows.filter { (!visibleOnly || $0.isOnscreen) && isStatusWindowOnRow($0.frame, row: row) }
      .sorted { $0.binding.id < $1.binding.id }
  }

  static func isStatusWindowOnRow(_ frame: ItemFrame, row: ItemFrame) -> Bool {
    // Unknown geometry remains relevant; only conclusively unrelated panels are omitted.
    guard frame.isUsable, row.isUsable else { return true }
    return frame.height <= 2 * row.height && frame.y < row.maxY && frame.maxY > row.y
  }

  /// Ranked sibling keys can be reassigned when one window disappears. A
  /// stale proxy must not activate the sibling that inherited its old rank.
  static func preservesSourceIdentity(original: ClassifiedSourceItem, current: ClassifiedSourceItem) -> Bool {
    guard let key = original.identity.persistentKey, current.identity.persistentKey == key,
      current.observation.processIdentifier == original.observation.processIdentifier,
      current.observation.metadata.identifierCandidate == original.observation.metadata.identifierCandidate
    else { return false }
    guard key.contains("#w") else { return true }
    guard let originalWindow = original.observation.statusWindowIdentifier else { return false }
    return current.observation.statusWindowIdentifier == originalWindow
  }

  // Some AX bridges return notImplemented for optional attributes. Match
  // discovery on in-place actions, while keeping pointer hit tests strict.
  nonisolated static func missingOptionalAttribute(_ result: AXError) -> Bool {
    result == .attributeUnsupported || result == .noValue || result == .notImplemented
  }

  nonisolated static func accessibilityIdentifier(result: AXError, value: CFTypeRef?,
    inPlace: Bool = false) throws -> String? {
    if missingOptionalAttribute(result), inPlace || result != .notImplemented { return nil }
    guard result == .success, let identifier = value as? String else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    return identifier
  }

  private nonisolated static func accessibilityIdentifier(of element: AXUIElement, inPlace: Bool = false) throws -> String? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &value)
    return try accessibilityIdentifier(result: result, value: value, inPlace: inPlace)
  }

  private nonisolated static func prepareActionRead(_ element: AXUIElement,
    until deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard let budget = scanBudget(until: deadline),
      AXUIElementSetMessagingTimeout(element, Float(min(0.2, budget))) == .success
    else { throw NativeMenuActionError.inventoryUnavailable }
  }

  private nonisolated static func actionAttribute(_ element: AXUIElement, _ attribute: String,
    until deadline: ContinuousClock.Instant, optional: Bool = false) throws -> CFTypeRef? {
    try prepareActionRead(element, until: deadline)
    var result: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &result)
    if optional && missingOptionalAttribute(status) { return nil }
    guard status == .success else { throw NativeMenuActionError.inventoryUnavailable }
    return result
  }

  /// Resolve the native AX item, including hidden and clipped sources.
  /// When the app owns several items, the one overlapping `expectedFrame`
  /// (the item's last known frame by default) is the target.
  private nonisolated static func accessibilityTarget(_ item: RawSourceItemObservation,
    expectedFrame: ItemFrame? = nil, deadline: ContinuousClock.Instant) throws
    -> (element: AXUIElement, frame: ItemFrame) {
    // Built only when thrown: constructing a failure logs it.
    var failure: MenuBarFailure { MenuBarFailure(L("Couldn’t verify this icon. Click it to try again.")) }
    guard NSRunningApplication(processIdentifier: item.processIdentifier)?.bundleIdentifier == item.bundleIdentifier else {
      throw failure
    }
    let application = AXUIElementCreateApplication(item.processIdentifier)
    guard let extrasValue = try actionAttribute(application, kAXExtrasMenuBarAttribute, until: deadline),
      CFGetTypeID(extrasValue) == AXUIElementGetTypeID() else { throw failure }
    let extras = unsafeDowncast(extrasValue, to: AXUIElement.self)
    var queue: [(AXUIElement, Int)] = [(extras, 0)]
    var visited: Set<AXUIElement> = [extras]
    var candidates: [AXUIElement] = []
    var index = 0
    while index < queue.count {
      let (element, depth) = queue[index]
      index += 1
      let role = try actionAttribute(element, kAXRoleAttribute, until: deadline) as? String
      guard accessibilityTraversalVisitsChildren(role: role) else {
        candidates.append(element)
        continue
      }
      guard depth < 5,
        let children = try actionAttribute(element, kAXChildrenAttribute, until: deadline, optional: true)
      else { continue }
      guard let children = children as? [AXUIElement],
        children.count <= AccessibilityInventoryTuning.maximumDescendantCount else { throw failure }
      for child in children {
        guard visited.insert(child).inserted else { continue }
        guard queue.count < AccessibilityInventoryTuning.maximumDescendantCount else { throw failure }
        queue.append((child, depth + 1))
      }
    }
    func geometry(of target: AXUIElement) throws -> ItemFrame {
      var pid: pid_t = 0
      guard let frame = try ItemFrame(axPosition: actionAttribute(target, kAXPositionAttribute, until: deadline),
        axSize: actionAttribute(target, kAXSizeAttribute, until: deadline)), frame.isUsable,
        AXUIElementGetPid(target, &pid) == .success, pid == item.processIdentifier else { throw failure }
      return frame
    }
    let matching = try candidates.filter { candidate in
      try prepareActionRead(candidate, until: deadline)
      return try accessibilityIdentifier(of: candidate, inPlace: expectedFrame == nil) == item.metadata.identifierCandidate
    }
    if matching.count == 1, let target = matching.first {
      return (target, try geometry(of: target))
    }
    guard let expected = expectedFrame ?? item.frame, expected.isUsable else { throw failure }
    var located: (AXUIElement, ItemFrame)?
    for candidate in matching {
      let frame = try geometry(of: candidate)
      guard frame.x < expected.maxX, frame.maxX > expected.x, frame.y < expected.maxY, frame.maxY > expected.y else { continue }
      guard located == nil else { throw failure }
      located = (candidate, frame)
    }
    guard let target = located else { throw failure }
    return target
  }

  // Keep AX objects on the worker. Only immutable geometry is returned to the main actor.
  private nonisolated static func selectedFrame(_ item: RawSourceItemObservation,
    expectedFrame: ItemFrame, deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(2))) async throws -> ItemFrame {
    let frame = try accessibilityTarget(item, expectedFrame: expectedFrame, deadline: deadline).frame
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw NativeMenuActionError.inventoryUnavailable }
    return frame
  }

  private func performAccessibilityAction(_ selected: ClassifiedSourceItem, action: AccessibilityAction, token: Int,
    deliveryStarted: @MainActor () -> Void = {}) async throws {
    try checkOperation(token)
    let item = selected.observation
    guard let owner = NSRunningApplication(processIdentifier: item.processIdentifier),
      owner.bundleIdentifier == item.bundleIdentifier else { throw NativeMenuActionError.inventoryUnavailable }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    var foreground: pid_t?
    let openedOwner = try await Self.deliverAccessibilityAction(item, action: action, deadline: deadline) { current, live in
      try self.checkOperation(token)
      guard try self.checkedEnvironment(allowingExpanded: true, verifying: current) == action.environment,
        self.inPlaceActivation(selected, window: current, environment: action.environment,
          inventory: action.inventory, live: live) == action.placement,
        !owner.isTerminated, ContinuousClock.now < deadline
      else { throw NativeMenuActionError.inventoryUnavailable }
      try self.requireIdleInput(checkingPointer: false)
      foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
      deliveryStarted()
    }
    try checkOperation(token)
    // Show may leave an existing window in the background. Complete that
    // command immediately, without stealing focus back after an app switch.
    if openedOwner, !owner.isTerminated, !owner.isActive, let foreground,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground {
      owner.activate(options: [])
    }
  }

  // A pre-attached menu can track at the hidden status window's negative
  // coordinates. Only an explicit command to show this exact app can stand
  // in for the primary press. Never infer a command from its position alone.
  nonisolated static func opensOwner(_ title: String, named name: String) -> Bool {
    !name.isEmpty && (title == "Show " + name || title == "Open " + name)
  }

  private struct OpenCommand: Equatable {
    let menu: AXUIElement
    let entry: AXUIElement
    let title: String
  }

  private nonisolated static func openCommand(on target: AXUIElement, for item: RawSourceItemObservation,
    action: AccessibilityAction, deadline: ContinuousClock.Instant) throws -> OpenCommand? {
    guard action.placement.canUseOpenCommand(for: action.name, activation: action.activation),
      let name = item.applicationName, !name.isEmpty else { return nil }
    let children = kAXChildrenAttribute as CFString
    func count(_ element: AXUIElement) throws -> Int? {
      try prepareActionRead(element, until: deadline)
      var count = 0
      let result = AXUIElementGetAttributeValueCount(element, children, &count)
      if missingOptionalAttribute(result) { return nil }
      guard result == .success else { throw NativeMenuActionError.inventoryUnavailable }
      return count
    }
    func value(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
      try actionAttribute(element, attribute, until: deadline, optional: true)
    }
    func first(_ parent: AXUIElement, role: String) throws -> AXUIElement? {
      try prepareActionRead(parent, until: deadline)
      var array: CFArray?, pid: pid_t = 0
      let result = AXUIElementCopyAttributeValues(parent, children, 0, 1, &array)
      if missingOptionalAttribute(result) { return nil }
      guard result == .success, let values = array as? [AXUIElement] else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      guard let child = values.first else { return nil }
      guard AXUIElementGetPid(child, &pid) == .success, pid == item.processIdentifier
      else { throw NativeMenuActionError.inventoryUnavailable }
      return try value(child, kAXRoleAttribute) as? String == role ? child : nil
    }
    guard try count(target) == 1, let menu = try first(target, role: kAXMenuRole),
      try value(target, kAXSelectedAttribute) as? Bool == false,
      (try count(menu) ?? 0) > 0, let entry = try first(menu, role: kAXMenuItemRole),
      let title = try value(entry, kAXTitleAttribute) as? String, opensOwner(title, named: name),
      try value(entry, kAXEnabledAttribute) as? Bool == true, try count(entry) == 0 else { return nil }
    try prepareActionRead(entry, until: deadline)
    var names: CFArray?
    let result = AXUIElementCopyActionNames(entry, &names)
    if missingOptionalAttribute(result) || result == .actionUnsupported { return nil }
    guard result == .success, let actions = names as? [String] else { throw NativeMenuActionError.inventoryUnavailable }
    guard actions.contains(action.name) else { return nil }
    return OpenCommand(menu: menu, entry: entry, title: title)
  }

  private nonisolated static func deliverAccessibilityAction(_ item: RawSourceItemObservation,
    action: AccessibilityAction, deadline: ContinuousClock.Instant,
    authorize: @MainActor (StatusWindow, [StatusWindow]) throws -> Void) async throws -> Bool {
    let (target, frame) = try accessibilityTarget(item, deadline: deadline)
    guard frame == item.frame else { throw NativeMenuActionError.inventoryUnavailable }
    let command = try openCommand(on: target, for: item, action: action, deadline: deadline)
    let destination = command?.entry ?? target
    if command == nil {
      try prepareActionRead(target, until: deadline)
      var actionNames: CFArray?
      guard AXUIElementCopyActionNames(target, &actionNames) == .success,
        (actionNames as? [String])?.contains(action.name) == true else { throw NativeMenuActionError.inventoryUnavailable }
    }
    let live = readStatusWindows(owners: [item.processIdentifier])
    let current = try revalidateActionTarget(item, target: target, window: action.window, readWindows: { live }) {
      let selected = try accessibilityTarget(item, deadline: deadline)
      guard try openCommand(on: selected.element, for: item, action: action, deadline: deadline) == command
      else { throw NativeMenuActionError.inventoryUnavailable }
      // Geometry and sibling lookup can outlast the first identifier read.
      guard ContinuousClock.now < deadline else { throw NativeMenuActionError.inventoryUnavailable }
      return (selected.element, selected.frame, try accessibilityIdentifier(of: selected.element, inPlace: true))
    }
    // The second AX traversal can block. When dispatch depends on a stale
    // visibility bit, check the owner's other displays again after that read.
    let needsCopies = action.placement == .hidden && (current.isOnscreen || item.overlappingWindowIdentifier != nil)
    try await authorize(current, needsCopies ? readStatusWindows(owners: [item.processIdentifier]) : live)
    try Task.checkCancellation()
    let result = AXUIElementPerformAction(destination, action.name as CFString)
    if result == .cannotComplete { throw NativeMenuActionError.responseTimedOut }
    guard result == .success else {
      throw MenuBarFailure(L("The native action did not confirm a response. Check the app before trying again."))
    }
    return command != nil
  }

  // Action names and the full window list can both block. A retained AX
  // reference can still answer after it leaves the menu bar, so resolve the
  // selected item again before marking delivery started.
  nonisolated static func revalidateActionTarget(_ item: RawSourceItemObservation, target: AXUIElement,
    window: StatusWindow, readWindows: () -> [StatusWindow],
    rebind: () throws -> (element: AXUIElement, frame: ItemFrame, identifier: String?)) throws -> StatusWindow {
    try Task.checkCancellation()
    guard let current = matchingActionWindow(for: item, in: readWindows()),
      current.binding == window.binding, current.binding.id == item.actionWindowIdentifier,
      current.frame == window.frame, current.isOnscreen == window.isOnscreen,
      current.isOnscreen == item.isOnscreen else { throw NativeMenuActionError.inventoryUnavailable }
    let selected = try? rebind()
    try Task.checkCancellation()
    guard let selected, CFEqual(target, selected.element), selected.frame == item.frame,
      selected.identifier == item.metadata.identifierCandidate else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    return current
  }

  nonisolated static func scanBudget(until deadline: ContinuousClock.Instant,
    now: ContinuousClock.Instant = .now) -> Double? {
    let duration = now.duration(to: deadline).components
    let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    guard seconds >= AccessibilityInventoryTuning.allowedScanBudgetSeconds.lowerBound else { return nil }
    return min(seconds, AccessibilityInventoryTuning.defaultScanBudgetSeconds)
  }

  private func freshInventory(token: Int,
    deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(3)),
    recheck: InventoryRecheck? = nil, onRecheck: () -> Void = {},
    activating selected: ClassifiedSourceItem? = nil) async throws -> InventorySnapshot {
    var snapshot = try await readActionInventory(token: token, deadline: deadline)
    if let recheck, snapshot.layoutReadiness == .unavailable {
      // The inventory excludes our controls. Check the new separator slot
      // independently and never repeat the move that put it there.
      let controls: MenuBarEnvironment?
      switch recheck {
      case .layout(.repositionedNativeInventory): controls = try checkedEnvironment()
      case .movement: controls = try checkedEnvironment(allowingExpanded: true)
      default: controls = nil
      }
      snapshot = try await Self.recheckLayoutInventory(in: snapshot, at: recheck, until: deadline) {
        try self.checkOperation(token)
        try self.requirePermission()
        try self.requireIdleInput()
        if let controls, self.environment() != controls { throw NativeMenuActionError.inventoryUnavailable }
        onRecheck()
        let replacement = try await self.readActionInventory(token: token, deadline: deadline)
        try self.requirePermission()
        try self.requireIdleInput()
        if let controls, self.environment() != controls { throw NativeMenuActionError.inventoryUnavailable }
        return replacement
      }
    }
    if snapshot.layoutReadiness == .unavailable {
      guard let selected, coversDropdownTimeouts(snapshot, selecting: selected)
      else { throw NativeMenuActionError.inventoryUnavailable }
    }
    // The WindowServer read preceded AX discovery. A row switch invalidates
    // the operation token and this snapshot before any target can use it.
    if noteInventory(snapshot) { try checkOperation(token) }
    return snapshot
  }

  // Owner lookup can briefly fail for several still-present status windows.
  // Mixed or truncated failures must still follow normal refusal handling.
  static func hasOnlyMissingOwners(_ snapshot: InventorySnapshot) -> Bool {
    let failures = snapshot.metrics.firstFailures
    guard snapshot.permission == .granted, snapshot.completeness == .incomplete,
      snapshot.isFresh(), !snapshot.metrics.budgetExceeded,
      !failures.isEmpty, failures.count == snapshot.metrics.incompleteApplicationCount,
      snapshot.metrics.cannotCompleteApplicationCount == 0,
      let windows = snapshot.statusWindows else { return false }
    return failures.allSatisfy { failure in
      failure.operation == .ownerUnavailable && !failure.budgetExceeded && failure.processIdentifier > 0
        && windows.contains { $0.processIdentifier == failure.processIdentifier }
    }
  }

  enum InventoryRecheck {
    case layout(DiagnosticHistory.SavedLayoutRefusal)
    case movement(excluding: Set<pid_t>)
  }

  // Replace a read before or after movement, within the original deadline. Never retry a move or
  // combine partial observations, even when every window appears unchanged.
  static func recheckLayoutInventory(in snapshot: InventorySnapshot, at stage: InventoryRecheck,
    until deadline: ContinuousClock.Instant,
    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(80)) },
    read: () async throws -> InventorySnapshot) async throws -> InventorySnapshot {
    guard ContinuousClock.now.advanced(by: .milliseconds(80)) < deadline else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    // A movement may outlast one slow, unrelated owner. Never retry a
    // participant or infer which window belongs to a multi-window owner.
    // Missing owner lookups must account for the entire partial scan.
    let timeout: AccessibilityScanFailure?
    switch stage {
    case .layout(.repositionedNativeInventory) where hasOnlyMissingOwners(snapshot):
      timeout = nil
    case .movement, .layout(.initialNativeInventory), .layout(.repositionedNativeInventory):
      guard snapshot.isFresh(), let failures = snapshot.timedOutOwners, failures.count == 1,
        let failure = failures.first, failure.operation == .message, failure.bundleIdentifier?.isEmpty == false,
        let windows = snapshot.statusWindows,
        windows.contains(where: { $0.processIdentifier == failure.processIdentifier }) else {
        throw NativeMenuActionError.inventoryUnavailable
      }
      if case .movement(let participants) = stage {
        guard !participants.contains(failure.processIdentifier),
          let window = windows.only(where: { $0.processIdentifier == failure.processIdentifier }),
          window.windowIdentifier > 0 else { throw NativeMenuActionError.inventoryUnavailable }
      }
      timeout = failure
    case .layout(.operationInventory), .layout(.finalConcealment):
      guard hasOnlyMissingOwners(snapshot) else { throw NativeMenuActionError.inventoryUnavailable }
      timeout = nil
    default: throw NativeMenuActionError.inventoryUnavailable
    }
    try Task.checkCancellation()
    try await pause()
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw NativeMenuActionError.inventoryUnavailable }
    let fresh = try await read()
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline, fresh.capturedAt > snapshot.capturedAt,
      fresh.layoutReadiness == .complete, fresh.statusWindows == snapshot.statusWindows else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    if let timeout {
      guard let item = fresh.items.only(where: { $0.observation.processIdentifier == timeout.processIdentifier }),
        item.observation.bundleIdentifier == timeout.bundleIdentifier, item.observation.role == "AXMenuBarItem",
        let id = item.observation.statusWindowIdentifier,
        let window = fresh.statusWindows?.only(where: { $0.windowIdentifier == id }),
        window.processIdentifier == timeout.processIdentifier, window.isOnscreen == item.observation.isOnscreen,
        window.frame.isUsable, let frame = item.observation.frame, frame.isUsable, window.frame.contains(frame)
      else { throw NativeMenuActionError.inventoryUnavailable }
    }
    return fresh
  }

  private func readActionInventory(token: Int, deadline: ContinuousClock.Instant) async throws -> InventorySnapshot {
    try checkOperation(token)
    let result = await actionInventory.read(deadline, until: deadline)
    try checkOperation(token)
    guard case .sample(let snapshot, let stable) = result, ContinuousClock.now < deadline else {
      throw NativeMenuActionError.inventoryUnavailable
    }
    let now = Date()
    let fresh = snapshot.isFresh(at: now)
    let readiness = snapshot.layoutReadiness
    let accepted = snapshot.permission == .granted && snapshot.completeness == .complete && fresh
    DiagnosticHistory.shared.record(.inventory, outcome: accepted ? .completed : .deferred,
      reason: accepted ? nil : (snapshot.permission != .granted ? .permissionDenied
        : (snapshot.completeness != .complete ? .scanIncomplete : .inventoryUnavailable)),
      metrics: snapshot.metrics, scanAgeMilliseconds: now.timeIntervalSince(snapshot.capturedAt) * 1000,
      protectedTimeouts: snapshot.completeness == .incomplete ? stable && readiness == .protectedTimeouts : nil)
    guard snapshot.permission == .granted else {
      throw MenuBarFailure(L("Allow TrayNook in System Settings → Privacy & Security → Accessibility, then try again."), reason: .permissionDenied)
    }
    guard stable, fresh else { throw NativeMenuActionError.inventoryUnavailable }
    return snapshot
  }

  private func post(_ specifications: [PointerEventSpecification], secondary: Bool, token: Int,
    interruption: NativeMenuActionError, target: StableTarget, allowingExpanded: Bool = false,
    deliveryStarted: @MainActor () -> Void = {}) async throws {
    guard let eventSource = CGEventSource(stateID: .privateState),
      let originalPointer = CGEvent(source: nil)?.location
    else { throw MenuBarFailure(L("macOS could not create a pointer event.")) }
    eventSource.localEventsSuppressionInterval = 0
    let button: CGMouseButton = secondary ? .right : .left
    // Build every event before pressing a button, including the emergency release.
    let events = try specifications.map { spec in
      guard let event = CGEvent(mouseEventSource: eventSource, mouseType: spec.kind,
        mouseCursorPosition: spec.location, mouseButton: button)
      else { throw MenuBarFailure(L("macOS could not create a pointer event.")) }
      event.flags = spec.commandOnly ? [.maskCommand] : []
      event.setIntegerValueField(.mouseEventClickState, value: 1)
      return event
    }
    guard let release = CGEvent(mouseEventSource: eventSource,
      mouseType: secondary ? .rightMouseUp : .leftMouseUp,
      mouseCursorPosition: originalPointer, mouseButton: button)
    else { throw MenuBarFailure(L("macOS could not prepare the pointer release.")) }
    var lastPoint = originalPointer
    hideCursor()
    defer {
      releasePointer()
      if let current = CGEvent(source: nil)?.location,
        Self.near(current, lastPoint), Self.physicalInputIsIdle(recentMovement: false) {
        CGWarpMouseCursorPosition(originalPointer)
      }
      showCursor()
    }
    try await Self.deliverPointerEvents(events, verifyPress: {
      try await self.verifyPointerTarget(target, token: token, allowingExpanded: allowingExpanded, afterMove: true)
    }, send: { event, pressing in
      try checkOperation(token)
      guard Self.physicalInputIsIdle(recentMovement: false),
        let current = CGEvent(source: nil)?.location, Self.near(current, lastPoint)
      else { throw interruption }
      if pressing {
        pendingRelease = release
        deliveryStarted()
      }
      event.post(tap: .cgSessionEventTap)
      if event.type == .leftMouseUp || event.type == .rightMouseUp { pendingRelease = nil }
      lastPoint = event.location
    }, pause: { try await self.pause(0.025, token: token) })
  }

  static func deliverPointerEvents(_ events: [CGEvent], verifyPress: () async throws -> Void,
    send: (CGEvent, Bool) throws -> Void, pause: () async throws -> Void) async throws {
    for event in events {
      // Hover can replace the item during the pause. Recheck before taking
      // ownership of the button, never between a press and its release.
      let pressing = event.type == .leftMouseDown || event.type == .rightMouseDown
      if pressing { try await verifyPress() }
      try send(event, pressing)
      try await pause()
    }
  }

  // An unacknowledged session post can already have released the button.
  // Repair a lost up only while the synthetic button is still down.
  static func needsSessionRelease(posted: Bool, sessionDown: Bool, physicalDown: Bool) -> Bool {
    !physicalDown && (!posted || sessionDown)
  }

  private func releasePointer() {
    activeEventRelay?.cancel()
    activeEventRelay = nil
    guard let release = pendingRelease else { return }
    if let drag = pendingDrag {
      let release = drag.fallbackIsCurrent(self) ? release : drag.sourceRelease
      release.flags = []
      if Self.needsSessionRelease(posted: drag.sessionReleasePosted,
        sessionDown: CGEventSource.buttonState(.combinedSessionState, button: .left),
        physicalDown: CGEventSource.buttonState(.hidSystemState, button: .left)),
        let sessionRelease = release.copy(), let pointer = CGEvent(source: nil)?.location {
        sessionRelease.location = pointer
        sessionRelease.post(tap: .cgSessionEventTap)
      }
      release.postToPid(drag.pid)
    } else {
      release.location = CGEvent(source: nil)?.location ?? release.location
      release.flags = []
      release.post(tap: .cgSessionEventTap)
    }
    pendingRelease = nil
    pendingDrag = nil
  }

  enum HitTarget: Sendable { case matched([StatusWindow], identifier: String?), unreachable, covered }
  typealias HitReader = LatestRead<RawSourceItemObservation, HitTarget>

  private func verifyPointerTarget(_ target: StableTarget, token: Int, allowingExpanded: Bool = false,
    afterMove: Bool = false) async throws {
    let window: StatusWindowBinding
    do { window = try await Self.verifyHitTarget(target.item.observation, probe: pointerProbe, row: target.row) }
    catch is MenuBarFailure where afterMove {
      // The verified hit disappeared or became covered before any button
      // event. Allow the promoted source to return without waiting for a menu.
      throw NativeMenuActionError.inventoryUnavailable
    }
    try checkOperation(token)
    guard target.snapshot.isFresh(),
      let expected = target.row.first(where: { $0.binding == window && $0.isOnscreen }),
      try checkedEnvironment(allowingExpanded: allowingExpanded, verifying: expected) == target.environment,
      pendingActivation.map({ $0.sourceWindow == window }) ?? true
    else { throw NativeMenuActionError.inventoryUnavailable }
    // The synthetic move is recent. The sender checks the actual pointer
    // position again immediately after this asynchronous probe.
    try requireIdleInput(checkingPointer: !afterMove)
  }

  /// The AX hit and role reads can block on another app. A late reply cannot
  /// authorize a click, even when it reports the expected PID and role.
  static func verifyHitTarget(_ item: RawSourceItemObservation, probe: HitReader,
    row: [StatusWindow]) async throws -> StatusWindowBinding {
    guard let before = boundStatusWindow(for: item, in: row, requiringOnscreen: true)
    else { throw NativeMenuActionError.inventoryUnavailable }
    let result = await probe.read(item)
    try Task.checkCancellation()
    switch result {
    case nil: throw NativeMenuActionError.inventoryUnavailable
    case .unreachable: throw MenuBarFailure(L("This item cannot be reached safely at its reported position."))
    case .covered: throw MenuBarFailure(L("Another interface covers this item. Close menus or windows and try again."))
    case .matched(let windows, let identifier):
      // An app can replace the AX item inside the same native window on hover.
      guard identifier == item.metadata.identifierCandidate,
        let after = matchingStatusWindow(for: item, in: windows, requiringOnscreen: true),
        after.binding == before.binding, after.frame == before.frame
      else { throw NativeMenuActionError.inventoryUnavailable }
      return after.binding
    }
  }

  private nonisolated static func hitTarget(_ item: RawSourceItemObservation) -> HitTarget {
    guard let frame = item.frame, frame.isUsable else { return .unreachable }
    // Sample the hit after the slow window enumeration. The main actor
    // checks the selected window again with the launcher and separator.
    let windows = readStatusWindows()
    let system = AXUIElementCreateSystemWide()
    var element: AXUIElement?
    guard AXUIElementSetMessagingTimeout(system, 0.2) == .success,
      AXUIElementCopyElementAtPosition(system, Float(frame.midX), Float(frame.midY), &element) == .success,
      let element, AXUIElementSetMessagingTimeout(element, 0.2) == .success
    else { return .unreachable }
    var pid: pid_t = 0
    var role: CFTypeRef?
    guard AXUIElementGetPid(element, &pid) == .success, pid == item.processIdentifier else { return .covered }
    guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success
    else { return .unreachable }
    guard role as? String == kAXMenuBarItemRole as String else { return .covered }
    do {
      let identifier = try accessibilityIdentifier(of: element)
      return .matched(windows, identifier: identifier)
    } catch { return .unreachable }
  }

  private func requirePermission() throws {
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
      throw MenuBarFailure(L("Allow TrayNook in System Settings → Privacy & Security → Accessibility, then try again."), reason: .permissionDenied)
    }
  }

  private func requireIdleInput(checkingKeys: Bool = true, checkingPointer: Bool = true) throws {
    guard Self.physicalInputIsIdle(recentMovement: checkingKeys && checkingPointer, checkingKeys: checkingKeys) else {
      throw NativeMenuActionError.inputNotIdle
    }
  }

  /// Waits at most one second for buttons, modifiers, and keys to be released.
  /// A long wait made the dropdown feel dead; a short one just reports it.
  private func waitForIdleInput(token: Int, checkingKeys: Bool = true, checkingPointer: Bool = true) async throws {
    for _ in 0..<10 {
      try checkOperation(token)
      if Self.physicalInputIsIdle(recentMovement: checkingKeys && checkingPointer, checkingKeys: checkingKeys) { return }
      try await pause(0.1, token: token)
    }
    try requireIdleInput(checkingKeys: checkingKeys, checkingPointer: checkingPointer)
  }

  /// A key can be released between digits or just before Return. Also give
  /// typing in another app time to settle before any automatic drag.
  static func returnInputIsQuiet(automatically: Bool = true, secondsSince: (CGEventType) -> TimeInterval = {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0)
  }) -> Bool {
    if automatically && (secondsSince(.keyDown) < 1 || secondsSince(.keyUp) < 1) { return false }
    return [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
      .scrollWheel, .leftMouseUp, .rightMouseUp, .otherMouseUp].allSatisfy { secondsSince($0) >= 0.5 }
  }

  static func physicalInputIsIdle(recentMovement: Bool, checkingKeys: Bool = true) -> Bool {
    for button in [CGMouseButton.left, .right, .center] {
      if CGEventSource.buttonState(.hidSystemState, button: button) { return false }
    }
    let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
    guard CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty else { return false }
    if !checkingKeys { return true }
    for key in CGKeyCode(0)..<CGKeyCode(128) {
      if CGEventSource.keyState(.hidSystemState, key: key) { return false }
    }
    if recentMovement {
      // Physical motion between our down and up still corrupts the drag even
      // with the pointer hidden; keep the macOS 15-tested settle window.
      for type in [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown] {
        if CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type) < 0.2 { return false }
      }
    }
    return true
  }

  private func checkOperation(_ token: Int) throws {
    try Task.checkCancellation()
    guard token == generation, separator != nil else { throw NativeMenuActionError.inventoryUnavailable }
    try requirePermission()
  }

  private func pause(_ seconds: Double, token: Int) async throws {
    try await Task.sleep(for: .seconds(seconds))
    try checkOperation(token)
  }

  private func checkedEnvironment(allowingExpanded: Bool = false, verifying target: StatusWindow? = nil) throws
    -> MenuBarEnvironment {
    guard let environment = environment(verifying: target) else { throw NativeMenuActionError.inventoryUnavailable }
    guard Self.launcherIsSafe(environment.launcher, boundary: environment.boundary,
        safeFrame: environment.safeFrame, expanded: allowingExpanded && isConcealed)
    else {
      nativeLog.error("unsafe geometry launcher=\(String(describing: environment.launcher), privacy: .public) boundary=\(String(describing: environment.boundary), privacy: .public) safe=\(String(describing: environment.safeFrame), privacy: .public)")
      throw MenuBarFailure(setupMessage(in: environment) ?? L("The menu-bar geometry is unavailable."), reason: .unsafeControlGeometry)
    }
    return environment
  }

  private static func inventoryScreens() -> [(id: UInt32, bounds: CGRect)] {
    let screens = NSScreen.screens
    let measured: [(id: UInt32, bounds: CGRect)] = screens.compactMap { screen in
      guard let id = Self.displayID(of: screen), let bounds = DisplayGeometry.bounds(of: id) else { return nil }
      return (id, bounds)
    }
    return measured.count == screens.count ? measured : []
  }

  /// Records which display the inventory's AX row is on. Items pushed behind
  /// the expanded separator lie outside every display, so onscreen items decide.
  @discardableResult
  func noteInventory(_ snapshot: InventorySnapshot,
    screens: @autoclosure () -> [(id: UInt32, bounds: CGRect)] = NativeMenuBarController.inventoryScreens()) -> Bool {
    updateInventoryDisplay(snapshot, screens: screens()).changed
  }

  /// A failed selection leaves the last active display in place for native
  /// controls, but that cached display is not evidence about this poll.
  func updateInventoryDisplay(_ snapshot: InventorySnapshot,
    screens: @autoclosure () -> [(id: UInt32, bounds: CGRect)] = NativeMenuBarController.inventoryScreens())
    -> (display: UInt32?, changed: Bool) {
    guard let display = Self.inventoryDisplay(for: snapshot.items.lazy.map(\.observation), screens: screens(),
      windows: snapshot.statusWindows)
    else { return (nil, false) }
    let changed = activeDisplay != nil && activeDisplay != display
    if activeDisplay != display { nativeLog.notice("menu-bar row now on display \(display)") }
    if changed { screenParametersChanged() }
    activeDisplay = display
    if changed { onMenuBarRowChange?() }
    return (display, changed)
  }

  static func inventoryDisplay(for observations: some Sequence<RawSourceItemObservation>,
    screens: @autoclosure () -> [(id: UInt32, bounds: CGRect)], windows: [StatusWindowState]? = nil) -> UInt32? {
    let sources = observations.filter { $0.role == kAXMenuBarItemRole as String && $0.isOnscreen == true
      && $0.frame?.isUsable == true }
    guard !sources.isEmpty else { return nil }
    let screens = screens()
    var outside: [RawSourceItemObservation] = []
    var display: UInt32?
    for source in sources {
      guard let frame = source.frame else { return nil }
      var match: UInt32?
      for screen in screens where screen.bounds.contains(frame.center) {
        guard match == nil, display == nil || display == screen.id else { return nil }
        match = screen.id
      }
      if let match { display = match } else { outside.append(source) }
    }
    guard let display else { return nil }
    guard !outside.isEmpty else { return display }
    // A stale onscreen bit can survive expansion. Only a separate, measured
    // AX peer establishes the row. This selection never authorizes a move.
    guard let windows, let screen = screens.first(where: { $0.id == display })?.bounds,
      let windowsByID = windows.indexedByWindowID() else { return nil }
    func boundWindow(_ source: RawSourceItemObservation) -> StatusWindowState? {
      guard let id = source.statusWindowIdentifier, id > 0, let frame = source.frame,
        source.processIdentifier > 0, sources.only(where: { $0.statusWindowIdentifier == id }) != nil,
        let window = windowsByID[id], window.isOnscreen, window.processIdentifier == source.processIdentifier,
        selectedReturnFrameMatches(frame, window: window.frame) else { return nil }
      return window
    }
    guard let row = sources.lazy.compactMap({ boundWindow($0)?.menuBarRow }).first(where: {
      $0.isUsable && $0.x == screen.minX && $0.y == screen.minY && $0.width == screen.width
    }) else { return nil }
    let bounds = screens.map(\.bounds)
    for source in outside {
      guard let frame = source.frame, let window = boundWindow(source), window.menuBarRow == nil,
        window.frame.y == row.y, window.frame.height == row.height,
        isOffscreenCopy(window.frame, axFrame: frame, displays: bounds)
      else { return nil }
    }
    return display
  }

  private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }

  struct ControlWindow {
    let id: UInt32
    let display: UInt32
    let frame: CGRect
    let isVisible: Bool
  }

  /// An expanded status window stretches left of its display; its right edge stays in the menu bar.
  static func controlDisplay(for frame: CGRect, menuBarRows: [(display: UInt32, frame: CGRect)]) -> UInt32? {
    guard ItemFrame(frame).isUsable else { return nil }
    return menuBarRows.only { row in
      frame.maxX >= row.frame.minX && frame.maxX <= row.frame.maxX
        && frame.midY >= row.frame.minY && frame.midY <= row.frame.maxY
    }?.display
  }

  /// AppKit can retain compact frames while WindowServer has already expanded the status item.
  static func controlButtonFrame(in window: CGRect, width: CGFloat, height: CGFloat) -> CGRect? {
    guard ItemFrame(window).isUsable, width.isFinite, height.isFinite,
      width > 0, height > 0, window.width >= width else { return nil }
    let height = min(height, window.height)
    return CGRect(x: window.midX - width / 2, y: window.midY - height / 2,
      width: width, height: height)
  }

  /// Keep the window identity and button rect together: targeted moves must
  /// use the same display's control that was used for safe-area validation.
  /// Expanded separators can report offscreen while their recovery edge remains visible.
  static func controlGeometry(home: ControlWindow, button: CGRect, on display: UInt32,
    statusWindows: [ControlWindow], allowingOffscreen: Bool = false,
    reportRefusal: (DiagnosticHistory.ControlGeometryRefusal.Check) -> Void = { _ in })
    -> (windowID: UInt32, button: CGRect)? {
    if home.display == display {
      guard home.isVisible || allowingOffscreen else {
        reportRefusal(.homeOffscreen)
        return nil
      }
      return (home.id, button)
    }
    let mirrors = statusWindows.filter {
      $0.id != home.id && $0.display == display && ($0.isVisible || allowingOffscreen)
        && abs($0.frame.width - home.frame.width) < 0.5
    }
    guard mirrors.count == 1, let mirror = mirrors.first else {
      reportRefusal(mirrors.isEmpty ? .mirrorUnavailable : .mirrorAmbiguous)
      return nil
    }
    // A 24 pt external bar is shorter than the home bar's button; clamp.
    let height = min(button.height, mirror.frame.height)
    return (mirror.id, CGRect(x: mirror.frame.minX + (button.minX - home.frame.minX),
      y: mirror.frame.midY - height / 2, width: button.width, height: height))
  }

  static func actionWindowMatches(_ target: StatusWindow, in metadata: [WindowMetadata]) -> Bool {
    guard let window = metadata.only(where: { $0.id == target.binding.id }), window.pid == target.binding.pid,
      target.isOnscreen == window.isVisible else { return false }
    let frame = target.frame
    return window.frame == frame.rect
  }

  private func environment(reportRefusal: (GeometryRefusal) -> Void = { _ in },
    verifying target: StatusWindow? = nil) -> MenuBarEnvironment? {
    guard let seed = environmentSeed() else {
      reportRefusal(.init(check: .appKitWindowUnavailable, control: .launcher))
      return nil
    }
    guard seed.boundaryID != nil else {
      reportRefusal(.init(check: .appKitWindowUnavailable, control: .separator))
      return nil
    }
    // The AX worker's window list may already be stale when the main actor
    // resumes. Read the selected window together with the controls.
    var ids = seed.windowIDs
    if let target { ids.append(target.binding.id) }
    let metadata = WindowMetadata.read(ids: ids)
    if let target, !Self.actionWindowMatches(target, in: metadata) { return nil }
    let controls = controlWindows(seed: seed, metadata: metadata)
    return environment(seed: seed, controls: controls, reportRefusal: reportRefusal)
  }

  private func environmentSeed() -> MenuBarEnvironmentSeed? {
    guard let launcherButton = launcher.button, let launcherWindow = launcherButton.window,
      let launcherID = UInt32(exactly: launcherWindow.windowNumber)
    else { return nil }
    let boundaryButton = separator?.isVisible == true ? separator?.button : nil
    let boundaryID = boundaryButton?.window.flatMap { UInt32(exactly: $0.windowNumber) }
    let screens = NSScreen.screens.compactMap { screen -> MenuBarEnvironmentSeed.Screen? in
      guard let display = Self.displayID(of: screen),
        let bounds = DisplayGeometry.bounds(of: display) else { return nil }
      let height = screen.auxiliaryTopRightArea?.height ?? NSStatusBar.system.thickness
      guard bounds.width > 0, height > 0 else { return nil }
      let safe = screen.auxiliaryTopRightArea ?? CGRect(
        x: screen.frame.minX, y: screen.frame.maxY - NSStatusBar.system.thickness,
        width: screen.frame.width, height: NSStatusBar.system.thickness)
      let safeFrame = ItemFrame(x: bounds.minX + safe.minX - screen.frame.minX,
        y: bounds.minY + screen.frame.maxY - safe.maxY, width: safe.width, height: safe.height)
      return MenuBarEnvironmentSeed.Screen(display: display, bounds: bounds,
        row: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: height),
        safeFrame: safeFrame, occlusionFrame: Self.cameraOcclusion(left: screen.auxiliaryTopLeftArea,
          right: screen.auxiliaryTopRightArea, screenFrame: screen.frame, displayBounds: bounds))
    }
    let controls = NSApp.windows.compactMap { window -> MenuBarEnvironmentSeed.Control? in
      guard String(describing: type(of: window)) == "NSStatusBarWindow",
        let id = UInt32(exactly: window.windowNumber) else { return nil }
      return MenuBarEnvironmentSeed.Control(id: id, appKitFrame: window.frame)
    }.sorted { $0.id < $1.id }
    return MenuBarEnvironmentSeed(generation: generation, inspectionRevision: inspectionRevision, isConcealed: isConcealed,
      concealedSourcePIDs: concealedSourcePIDs, activeDisplay: activeDisplay,
      ownPID: ProcessInfo.processInfo.processIdentifier, screens: screens, controls: controls,
      boundaryID: boundaryID, launcherID: launcherID,
      boundarySize: boundaryButton.flatMap { button in
        separator.map { CGSize(width: $0.length, height: button.bounds.height) }
      },
      launcherSize: launcherButton.bounds.size)
  }

  private func controlWindows(seed: MenuBarEnvironmentSeed, metadata: [WindowMetadata]) -> [ControlWindow] {
    let rows = seed.screens.map { (display: $0.display, frame: $0.row) }
    let statusWindowIDs = Set(seed.windowIDs)
    return metadata.compactMap { window -> ControlWindow? in
      guard window.pid == seed.ownPID, statusWindowIDs.contains(window.id),
        let display = Self.controlDisplay(for: window.frame, menuBarRows: rows) else { return nil }
      return ControlWindow(id: window.id, display: display, frame: window.frame, isVisible: window.isVisible)
    }
  }

  private func launcherInRow(seed: MenuBarEnvironmentSeed, controls: [ControlWindow],
    reportRefusal: (GeometryRefusal) -> Void = { _ in })
    -> (screen: MenuBarEnvironmentSeed.Screen, windowID: UInt32, button: ItemFrame, safeFrame: ItemFrame)? {
    guard let launcherHome = controls.first(where: { $0.id == seed.launcherID }),
      let target = seed.screens.first(where: { $0.display == seed.activeDisplay })
        ?? seed.screens.first(where: { $0.display == launcherHome.display }) else {
      reportRefusal(.init(check: .nativeWindowUnbound, control: .launcher))
      return nil
    }
    guard let launcherFrame = Self.controlButtonFrame(in: launcherHome.frame,
      width: seed.launcherSize.width, height: seed.launcherSize.height) else {
      reportRefusal(.init(check: .buttonFrameInvalid, control: .launcher))
      return nil
    }
    guard let launcher = Self.controlGeometry(home: launcherHome, button: launcherFrame,
      on: target.display, statusWindows: controls,
      reportRefusal: { reportRefusal(.init(check: $0, control: .launcher)) }) else { return nil }
    guard let rowWindow = controls.first(where: { $0.id == launcher.windowID }) else {
      reportRefusal(.init(check: .nativeWindowUnbound, control: .launcher))
      return nil
    }
    let button = launcher.button
    return (target, launcher.windowID, ItemFrame(button),
      Self.menuBarSafeFrame(horizontalArea: target.safeFrame, controlWindow: rowWindow.frame))
  }

  private func environment(seed: MenuBarEnvironmentSeed, controls: [ControlWindow],
    reportRefusal: (GeometryRefusal) -> Void = { _ in }) -> MenuBarEnvironment? {
    guard !seed.screens.isEmpty else {
      reportRefusal(.init(check: .displayRowsUnavailable))
      return nil
    }
    guard let boundaryHome = controls.first(where: { $0.id == seed.boundaryID }) else {
      reportRefusal(.init(check: .nativeWindowUnbound, control: .separator))
      return nil
    }
    guard let size = seed.boundarySize,
      let boundaryFrame = Self.controlButtonFrame(in: boundaryHome.frame, width: size.width, height: size.height) else {
      reportRefusal(.init(check: .buttonFrameInvalid, control: .separator))
      return nil
    }
    guard let launcher = launcherInRow(seed: seed, controls: controls, reportRefusal: reportRefusal),
      let boundaryGeometry = Self.controlGeometry(home: boundaryHome, button: boundaryFrame,
        on: launcher.screen.display, statusWindows: controls, allowingOffscreen: seed.isConcealed,
        reportRefusal: { reportRefusal(.init(check: $0, control: .separator)) }) else { return nil }
    let target = launcher.screen
    let bounds = target.bounds
    return MenuBarEnvironment(display: target.display, displayWidth: bounds.width,
      displayFrame: ItemFrame(bounds),
      safeFrame: launcher.safeFrame,
      occlusionFrame: target.occlusionFrame,
      boundary: ItemFrame(boundaryGeometry.button),
      launcher: launcher.button,
      boundaryWindowID: boundaryGeometry.windowID,
      launcherWindowID: launcher.windowID)
  }

  static func cameraOcclusion(left: CGRect?, right: CGRect?, screenFrame: CGRect,
    displayBounds: CGRect) -> ItemFrame? {
    guard let left, let right, left.maxX < right.minX else { return nil }
    let bottom = max(left.minY, right.minY)
    let top = min(left.maxY, right.maxY)
    guard bottom < top else { return nil }
    return ItemFrame(x: displayBounds.minX + left.maxX - screenFrame.minX,
      y: displayBounds.minY + screenFrame.maxY - top,
      width: right.minX - left.maxX, height: top - bottom)
  }

  static func menuBarSafeFrame(horizontalArea: ItemFrame, controlWindow: CGRect) -> ItemFrame {
    // The global status-bar thickness and auxiliary notch area can both be
    // shorter than this row's actual controls. Keep the notch's horizontal
    // limits, but measure the vertical band from the bound native window.
    ItemFrame(x: horizontalArea.x, y: controlWindow.minY - 1,
      width: horizontalArea.width, height: controlWindow.height + 2)
  }

  static func launcherIsSafe(_ launcher: ItemFrame, boundary: ItemFrame,
    safeFrame: ItemFrame, expanded: Bool) -> Bool {
    guard launcher.isUsable, boundary.isUsable, safeFrame.isUsable,
      safeFrame.contains(launcher), launcher.minX >= boundary.maxX - 1,
      boundary.y < launcher.maxY, boundary.maxY > launcher.y
    else { return false }
    let visibleBoundary = expanded
      ? ItemFrame(x: boundary.maxX - 2, y: boundary.y, width: 2, height: boundary.height)
      : boundary
    return safeFrame.contains(visibleBoundary)
  }

  static func hiddenSide(_ frame: ItemFrame, boundary: ItemFrame) -> Bool? {
    guard frame.isUsable, boundary.isUsable,
      frame.y < boundary.maxY, frame.maxY > boundary.y else { return nil }
    if frame.maxX <= boundary.minX + 1 { return true }
    if frame.minX >= boundary.maxX - 1 { return false }
    return nil
  }

  static func checkedHiddenSide(_ frame: ItemFrame, boundary: ItemFrame) throws -> Bool {
    guard let behind = hiddenSide(frame, boundary: boundary) else {
      // Unknown geometry must retain recovery without authorizing a native move.
      throw NativeMenuActionError.inventoryUnavailable
    }
    return behind
  }

  static func visibleSideIsSafe(_ frame: ItemFrame, safeFrame: ItemFrame) -> Bool {
    // Concealment grows left; a right-side system window may extend past the screen edge.
    frame.isUsable && safeFrame.isUsable
      && frame.minX >= safeFrame.minX && frame.minX < safeFrame.maxX
      && frame.y >= safeFrame.y && frame.maxY <= safeFrame.maxY
  }

  private static func mayHide(_ item: ClassifiedSourceItem, allowedKeys: Set<String>) -> Bool {
    guard let bundle = item.observation.bundleIdentifier, let key = item.identity.persistentKey else {
      return false
    }
    return !bundle.hasPrefix("com.apple.") && allowedKeys.contains(key) && item.manageability != .protected
  }

  static func canConceal(_ items: [ClassifiedSourceItem],
    allowedKeys: Set<String>, boundary: ItemFrame, safeFrame: ItemFrame,
    displayFrame: ItemFrame? = nil, occlusionFrame: ItemFrame? = nil) -> Bool {
    items.allSatisfy { item in
      let clipped = displayFrame.map {
        isClipped(item.observation, boundary: boundary, displayFrame: $0, occlusionFrame: occlusionFrame)
      } ?? false
      if clipped, let frame = item.observation.frame,
        item.observation.isOnscreen == false || occlusionFrame?.contains(frame) == true {
        return true
      }
      if let frame = item.observation.frame, let displayFrame,
        outsideDisplay(frame, display: displayFrame) { return true }
      guard let frame = item.observation.frame,
        let behind = hiddenSide(frame, boundary: boundary) else { return false }
      guard behind else { return visibleSideIsSafe(frame, safeFrame: safeFrame) }
      guard safeFrame.contains(frame) || clipped else { return false }
      return mayHide(item, allowedKeys: allowedKeys)
    }
  }

  /// The returned sources must all be restored before accepting the expanded layout.
  @discardableResult static func validateConcealment(_ items: [ClassifiedSourceItem],
    allowedKeys: Set<String>, boundary: ItemFrame, safeFrame: ItemFrame,
    displayFrame: ItemFrame? = nil, occlusionFrame: ItemFrame? = nil,
    statusWindows: [StatusWindowState]? = nil, restoringClipped: Set<String> = [],
    previousItems: [ClassifiedSourceItem] = []) throws -> [ClassifiedSourceItem] {
    var pending: [ClassifiedSourceItem] = []
    var availableWidth = boundary.maxX - safeFrame.minX - 2
    // AX describes one display. The separator grows on every display. An
    // onscreen window on another row can veto the clipped-item exception,
    // but cannot identify a sibling or authorize a drag.
    if let displayFrame {
      for item in items where !mayHide(item, allowedKeys: allowedKeys) {
        let source = item.observation
        guard let frame = source.frame, hiddenSide(frame, boundary: boundary) == true else { continue }
        let clipped = isClipped(source, boundary: boundary, displayFrame: displayFrame, occlusionFrame: occlusionFrame)
        guard clipped || outsideDisplay(frame, display: displayFrame) else { continue }
        let requested = clipped && canRestoreClipped(item, keys: restoringClipped)
        guard let statusWindows else {
          if requested { throw NativeMenuActionError.inventoryUnavailable }
          continue
        }
        let owned = statusWindows.filter { $0.processIdentifier == source.processIdentifier }
        let visibleElsewhere = owned.contains { window in
          window.isOnscreen && window.menuBarRow.map { !displayFrame.contains($0) } == true
        }
        guard requested || visibleElsewhere else { continue }
        // A saved singleton needs the same positive AX and native binding
        // on a single display as it does when additional mirrors are present.
        let mirrors = owned.filter { $0.windowIdentifier != source.statusWindowIdentifier }
        guard requested, source.processIdentifier > 0,
          items.only(where: { $0.observation.processIdentifier == source.processIdentifier
            || $0.observation.bundleIdentifier == source.bundleIdentifier }) != nil,
          let id = source.statusWindowIdentifier, id > 0,
          let primary = owned.first(where: { $0.windowIdentifier == id }),
          statusWindows.hasUniqueWindowIDs,
          primary.isOnscreen == source.isOnscreen, displayFrame.contains(primary.frame),
          selectedReturnFrameMatches(frame, window: primary.frame),
          hiddenSide(primary.frame, boundary: boundary) == true,
          mirrors.allSatisfy({ mirror in
            guard let row = mirror.menuBarRow else { return false }
            return mirror.isOnscreen && mirror.frame.width == primary.frame.width
              && !displayFrame.contains(row) && row.contains(mirror.frame)
              && mirrors.only(where: { $0.menuBarRow == row }) != nil
          }) else {
          if !visibleElsewhere {
            throw MenuBarFailure(L("macOS has clipped this item. Free some menu-bar space, then retry moving it to Menu Bar."), reason: .unsafeConcealment)
          }
          throw MenuBarFailure(L("A clipped item may still be visible on another display. Command-drag it to the right of TrayNook there, then choose Resume Layout."), reason: .unsafeConcealment)
        }
        availableWidth -= primary.frame.width
        guard availableWidth >= 0 else {
          throw MenuBarFailure(L("macOS has clipped this item. Free some menu-bar space, then retry moving it to Menu Bar."), reason: .unsafeConcealment)
        }
        pending.append(item)
      }
    }
    let blocked = items.filter {
      !canConceal([$0], allowedKeys: allowedKeys, boundary: boundary, safeFrame: safeFrame,
        displayFrame: displayFrame, occlusionFrame: occlusionFrame)
    }
    guard !blocked.isEmpty else {
      return pending.sorted { $0.observation.frame!.minX > $1.observation.frame!.minX }
    }
    for item in blocked {
      nativeLog.error("conceal blocked: \(item.identity.persistentKey ?? item.observation.runtimeID, privacy: .public) frame=\(String(describing: item.observation.frame), privacy: .public) onscreen=\(String(describing: item.observation.isOnscreen), privacy: .public) boundary=\(String(describing: boundary), privacy: .public)")
    }
    // WindowServer is sampled before AX. During a horizontal shift, one
    // previously bound item can appear as an unbound AX item plus its old
    // native window. That is evidence to rescan, never permission to hide.
    func lostHiddenBinding(_ window: RawSourceItemObservation) -> Bool {
      guard window.role == "UnverifiedStatusWindow", window.isOnscreen == true,
        let id = window.statusWindowIdentifier, id > 0, window.processIdentifier > 0,
        let bundle = window.bundleIdentifier, allowedKeys.contains(bundle) else { return false }
      guard let old = previousItems.only(where: { $0.observation.statusWindowIdentifier == id }),
        old.observation.role == "AXMenuBarItem",
        old.observation.processIdentifier == window.processIdentifier, old.observation.bundleIdentifier == bundle,
        old.identity.persistentKey == bundle, mayHide(old, allowedKeys: allowedKeys),
        let source = items.only(where: { $0.observation.role == "AXMenuBarItem" && $0.observation.bundleIdentifier == bundle }),
        mayHide(source, allowedKeys: allowedKeys),
        source.observation.statusWindowIdentifier == nil, source.observation.isOnscreen == nil,
        preservesSourceIdentity(original: old, current: source) else { return false }
      return true
    }
    // Any independently confirmed obstacle still stops recovery.
    if blocked.allSatisfy({ item in
      guard let frame = item.observation.frame else { return true }
      return hiddenSide(frame, boundary: boundary) == nil || lostHiddenBinding(item.observation)
    }) { throw NativeMenuActionError.inventoryUnavailable }
    let obstacles = blocked.compactMap {
      ConcealmentObstacle($0, windows: statusWindows ?? [], items: items, boundary: boundary, safeFrame: safeFrame)
    }
    throw MenuBarFailure(L("A new, protected, or unassigned item would be hidden. Choose Apply Saved Layout to keep it visible before hiding."),
      reason: .unsafeConcealment, obstacles: obstacles.count == blocked.count ? obstacles : nil)
  }

  static func outsideDisplay(_ frame: ItemFrame, display: ItemFrame) -> Bool {
    frame.isUsable && display.isUsable && (frame.maxX <= display.minX || frame.minX >= display.maxX
      || frame.maxY <= display.y || frame.y >= display.maxY)
  }

  static func isClipped(_ item: RawSourceItemObservation, boundary: ItemFrame,
    displayFrame: ItemFrame, occlusionFrame: ItemFrame? = nil) -> Bool {
    guard let frame = item.frame,
      frame.isUsable, boundary.isUsable, displayFrame.isUsable,
      frame.y < boundary.maxY, frame.maxY > boundary.y,
      displayFrame.contains(frame)
    else { return false }
    if item.isOnscreen == false { return true }
    // WindowServer can report a window as onscreen while the physical camera
    // cutout covers all or part of its pointer target.
    guard let occlusionFrame, displayFrame.contains(occlusionFrame) else { return false }
    return frame.minX < occlusionFrame.maxX && frame.maxX > occlusionFrame.minX
      && frame.y < occlusionFrame.maxY && frame.maxY > occlusionFrame.y
  }

  private static func near(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
    abs(lhs.x - rhs.x) <= 2 && abs(lhs.y - rhs.y) <= 2
  }

  @objc private func separatorClicked() { reveal(); onExternalReveal?() }
  @objc private func environmentChanged(_ notification: Notification) {
    if notification.name == NSApplication.didChangeScreenParametersNotification {
      screenParametersChanged()
    } else if let onSessionSuspend {
      onSessionSuspend(notification.name.rawValue)
    } else { reveal() }
  }
}

/// Short-lived public event taps route only our tagged move events. Unrelated
/// physical events pass unchanged and are never recorded or suppressed.
@MainActor
final class TargetedMenuBarEventRelay {
  let event: CGEvent
  let pid: Int32
  let tag = Int64.random(in: 1...Int64.max)
  private var processTap: CFMachPort?
  private var sessionTap: CFMachPort?
  private var delivered = false
  private var postingRejected = false
  private var cancelled = false
  private let onPosting: (() -> Bool)?
  private let onDelivered: (() -> Void)?

  init(event: CGEvent, pid: Int32, onPosting: (() -> Bool)? = nil,
    onDelivered: (() -> Void)? = nil) {
    self.event = event
    self.pid = pid
    self.onPosting = onPosting
    self.onDelivered = onDelivered
  }

  func cancel() {
    cancelled = true
    if let processTap { CFMachPortInvalidate(processTap) }
    if let sessionTap { CFMachPortInvalidate(sessionTap) }
  }

  func send() async throws {
    try Task.checkCancellation()
    event.setIntegerValueField(.eventSourceUserData, value: tag)
    let context = Unmanaged.passUnretained(self).toOpaque()
    processTap = CGEvent.tapCreateForPid(pid: pid, place: .tailAppendEventTap,
      options: .defaultTap, eventsOfInterest: 1, callback: { _, type, incoming, context in
        guard let context else { return Unmanaged.passUnretained(incoming) }
        let consumed = MainActor.assumeIsolated {
          let relay = Unmanaged<TargetedMenuBarEventRelay>.fromOpaque(context).takeUnretainedValue()
          guard !relay.cancelled, type == .null,
            incoming.getIntegerValueField(.eventSourceUserData) == relay.tag else { return false }
          if let tap = relay.processTap { CGEvent.tapEnable(tap: tap, enable: false) }
          guard relay.onPosting?() != false else { relay.postingRejected = true; return true }
          relay.event.post(tap: .cgSessionEventTap)
          return true
        }
        return consumed ? nil : Unmanaged.passUnretained(incoming)
      }, userInfo: context)
    sessionTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
      options: .listenOnly, eventsOfInterest: 1 << event.type.rawValue, callback: { _, type, incoming, context in
        guard let context else { return Unmanaged.passUnretained(incoming) }
        MainActor.assumeIsolated {
          let relay = Unmanaged<TargetedMenuBarEventRelay>.fromOpaque(context).takeUnretainedValue()
          // WindowServer rewrites the routing PID at this tap. Match our tag
          // and window fields, then forward the stored event to the bound PID.
          guard !relay.cancelled, !relay.delivered, type == relay.event.type,
            incoming.getIntegerValueField(.eventSourceUserData) == relay.tag,
            incoming.getIntegerValueField(.mouseEventWindowUnderMousePointer)
              == relay.event.getIntegerValueField(.mouseEventWindowUnderMousePointer),
            incoming.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
              == relay.event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
          else { return }
          if let tap = relay.sessionTap { CGEvent.tapEnable(tap: tap, enable: false) }
          relay.event.postToPid(relay.pid)
          relay.delivered = true
          relay.onDelivered?()
        }
        return Unmanaged.passUnretained(incoming)
      }, userInfo: context)
    defer {
      if let processTap { CFMachPortInvalidate(processTap) }
      if let sessionTap { CFMachPortInvalidate(sessionTap) }
    }
    // Built only when thrown: constructing a failure logs it.
    var failure: MenuBarFailure { MenuBarFailure(L("macOS could not route this item's move. Other hidden items remain hidden.")) }
    guard let processTap, let sessionTap,
      let processSource = CFMachPortCreateRunLoopSource(nil, processTap, 0),
      let sessionSource = CFMachPortCreateRunLoopSource(nil, sessionTap, 0),
      let marker = CGEvent(source: nil) else { throw failure }
    CFRunLoopAddSource(CFRunLoopGetMain(), processSource, .commonModes)
    CFRunLoopAddSource(CFRunLoopGetMain(), sessionSource, .commonModes)
    defer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), processSource, .commonModes)
      CFRunLoopRemoveSource(CFRunLoopGetMain(), sessionSource, .commonModes)
    }
    marker.type = .null
    marker.setIntegerValueField(.eventSourceUserData, value: tag)
    marker.postToPid(pid)
    guard try await Self.waitForDelivery(delivered: { self.delivered },
      cancelled: { self.cancelled }, postingRejected: { self.postingRejected }) else { throw failure }
  }

  static func waitForDelivery(delivered: () -> Bool, cancelled: () -> Bool,
    postingRejected: () -> Bool, sleep: () async throws -> Void = { try await Task.sleep(for: .milliseconds(10)) })
    async throws -> Bool {
    func checkDelivery() throws -> Bool {
      if delivered() { return true }
      guard !cancelled() else { throw CancellationError() }
      try Task.checkCancellation()
      if postingRejected() { throw NativeMenuActionError.inputInterrupted }
      return false
    }
    for _ in 0..<25 {
      if try checkDelivery() { return true }
      do { try await sleep() }
      catch {
        if delivered() { return true }
        throw error
      }
    }
    // The last sleep can also receive a relay callback before it resumes.
    return try checkDelivery()
  }
}
