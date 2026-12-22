import AppKit
import ApplicationServices
import Combine
import InventoryIdentityCore
import ServiceManagement
import os

let modelLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "io.github.mahenzon.TrayNook", category: "model")

@MainActor
final class AppModel: ObservableObject {
  @Published var layout = SavedLayout() {
    didSet { if layout != oldValue { observationRevision &+= 1 } }
  }
  @Published var items: [ClassifiedSourceItem] = [] {
    didSet {
      guard items != oldValue else { return }
      observationRevision &+= 1
      let next = InventoryIndex(items)
      for bundle in next.changedOwners(since: inventory) {
        applicationIcons.invalidate(bundle: bundle)
      }
      inventory = next
    }
  }
  private var inventory = InventoryIndex([])
  @Published var permissionGranted = false {
    didSet { if permissionGranted != oldValue { observationRevision &+= 1 } }
  }
  @Published private var layoutReadiness = LayoutReadiness.unavailable
  var usingProtectedTimeouts: Bool { layoutReadiness == .protectedTimeouts }
  var scanComplete: Bool {
    get { layoutReadiness == .complete }
    set { layoutReadiness = newValue ? .complete : .unavailable }
  }
  @Published var scanning = false
  @Published var busy = false {
    didSet { if busy != oldValue { observationRevision &+= 1 } }
  }
  @Published private var pendingPlacements: [String: PlacementBacklog.Request] = [:]
  var pendingPlacementKeys: Set<String> { Set(pendingPlacements.keys) }
  @Published private(set) var deferredPlacements = PlacementBacklog()
  private var placementOperationRunning = false
  private var placementStatuses: [String: String] = [:]
  private var pendingVisiblePlacements: [String: NativeMenuBarController.VisiblePlacement] = [:]
  private var automaticPlacementKeys: Set<String> = []
  @Published var concealed = false
  @Published private var visibleMirrors = Set<NativeMenuBarController.StatusWindowBinding>()
  var visibleMirrorKeys: Set<String> { Set(visibleMirrors.compactMap(\.bundle)) }
  @Published private(set) var offscreenMenuBarKeys = Set<String>()
  @Published private(set) var nativeSetupMessage: String?
  @Published private var nativeItemStates: [String: NativeMenuBarController.ItemInspection] = [:]
  @Published private(set) var menuBarPreviewOrder: NativeMenuBarController.PreviewMenuBarOrder?
  @Published var message: String?
  @Published var recoveryRequired = false {
    didSet { if recoveryRequired != oldValue { observationRevision &+= 1 } }
  }
  private var incompleteScans = 0
  private var lastCompleteStatusWindows: [StatusWindowState]?
  private var waitingForDisplayInventory = false
  private var rankedDisplayCandidate: RankedDisplayBindings?
  private var rankedDisplayScans = 0
  private var displayChangeRevision = 0
  private var operationDisplayRevision = 0
  private var canFollowActiveRow = false
  private var unsafeScans = 0
  private struct MisplacedSource: Hashable {
    let bundle: String?
    let pid: Int32
    let window: UInt32?
    let runtimeID: String?

    init(_ source: RawSourceItemObservation) {
      bundle = source.bundleIdentifier
      pid = source.processIdentifier
      window = source.statusWindowIdentifier.flatMap { $0 == 0 ? nil : $0 }
      runtimeID = window == nil ? source.runtimeID : nil
    }
  }
  private var previousMisplacements: Set<MisplacedSource> = []
  private(set) var lastReveal: DiagnosticsReport.Event?
  private var operationInitialReveal: DiagnosticsReport.Event?
  @Published var selectedTab = 0 {
    didSet { if selectedTab == 2 && oldValue != 2 { refreshLoginStatus() } }
  }
  @Published var loginEnabled: Bool
  @Published var screenRecordingGranted = ProxyImageCapture.isAuthorized {
    didSet {
      // Even an incomplete AX scan can report revocation before image refresh runs.
      if !screenRecordingGranted && !proxyImages.isEmpty { proxyImages = [:] }
    }
  }
  /// Keyed by persistent identity. Session-only cache of each dropdown item's
  /// last onscreen capture while menu-bar glyphs are enabled and authorized.
  @Published var proxyImages: [String: ProxyImage] = [:]
  let native: NativeMenuBarController
  let undoManager = UndoManager()
  var closeDropdown: (() -> Void)?
  var showSettings: (() -> Void)?
  private let store: LayoutStore?
  private let loginItemStatus: LoginItemStatus
  private let applicationIcons = ApplicationIconCache()
  private var runningApplicationsObservation: NSKeyValueObservation?
  private var applicationObservers: [NSObjectProtocol] = []
  private let applyMenuBarOrder: (@MainActor ([ClassifiedSourceItem]) async throws -> Void)?
  private var scanTask: Task<Void, Never>?
  private var pendingRefreshShowsProgress: Bool?
  private var pollTask: Task<Void, Never>?
  private var operationTask: Task<Void, Never>?
  private(set) var pendingMenuBarOrder: [ClassifiedSourceItem]?
  private var scanGeneration = 0
  private var observationRevision = 0
  private let currentAccessibilityPermission: @MainActor () -> Bool
  private let inventoryService: InventoryService
  private let recoveryScheduler = RecoveryScheduler()
  private let diagnosticHistory: DiagnosticHistory
  private var lastDiagnosticInventory: (reason: DiagnosticHistory.Reason?, protectedTimeouts: Bool, recordedAt: Date)?
  private var attemptedLaunchRestore = false
  private var launchRestoreRunning = false
  /// After sleep or a session change the saved layout resumes once things settle.
  @Published private(set) var reapplyNotBefore: Date? {
    didSet { if let date = reapplyNotBefore { scheduleRecovery(after: max(0.25, date.timeIntervalSinceNow)) } }
  }
  private var recoveringLayout = false
  private var applyingFullLayout = false
  @Published private var sleeping = false
  @Published private var sessionInactive = false
  private var restoreAfterResume = false
  private var sessionSuspended: Bool { sleeping || sessionInactive }
  private var panelWatch: Task<Void, Never>?
  /// True while the dropdown is open; a promoted item waits until it closes.
  private(set) var dropdownShown = false
  @Published private(set) var activeProxyKey: String?
  @Published private(set) var observingMenu = false

  func dropdownClosed() {
    dropdownShown = false
    if !busy, !observingMenu, !native.hasPendingActivation,
      reapplyNotBefore != nil || deferredPlacements.isWaiting || !attemptedLaunchRestore {
      scheduleRecovery(after: 0.25)
    }
    guard native.hasPendingActivation, !busy, !observingMenu, !waitingForDisplayInventory else { return }
    cancelPanelWatch()
    modelLog.notice("dropdown closed; returning the promoted item")
    runOperation(restoreSettingsFocus: false, revealOnFailure: false, deactivateApp: false,
      diagnosticContext: "selectedReturn") {
      try await self.returnPromotedItem(automatically: true)
      self.message = nil
    }
  }
  private var hasAcceptedSnapshot = false
  private var savedMenuBarKeys: Set<String> = []
  private var previousItems: [ClassifiedSourceItem] = []
  private var rankedOwners: [Int32: NSRunningApplication] = [:]
  private var hiddenSourceRepairs: [String: HiddenSourceRepair] = [:]

  init(native: NativeMenuBarController, store: LayoutStore?,
    applyMenuBarOrder: (@MainActor ([ClassifiedSourceItem]) async throws -> Void)? = nil,
    loginItemStatus: LoginItemStatus? = nil,
    currentAccessibilityPermission: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
    inventoryScanner: any InventoryScanning = AccessibilityInventoryScanner(),
    diagnosticHistory: DiagnosticHistory = .shared,
    sourceStatusSnapshot: @escaping @Sendable () -> [StatusWindowState]? = AccessibilityInventoryScanner.sourceStatusSnapshot) {
    self.native = native
    self.store = store
    self.applyMenuBarOrder = applyMenuBarOrder
    self.currentAccessibilityPermission = currentAccessibilityPermission
    inventoryService = InventoryService(scanner: inventoryScanner, sourceStatusSnapshot: sourceStatusSnapshot)
    self.diagnosticHistory = diagnosticHistory
    let loginItemStatus = loginItemStatus ?? LoginItemStatus()
    self.loginItemStatus = loginItemStatus
    loginEnabled = loginItemStatus.isEnabled
    do {
      layout = try store?.load() ?? SavedLayout()
      // Discovery also appends new items. Only saved or explicitly requested
      // assignments can authorize restoring a clipped source.
      savedMenuBarKeys = Set(layout.items.filter { $0.placement == .menuBar }.map(\.id))
    }
    catch {
      recoveryRequired = true
      recordReveal(.operationFailure, failure: "layoutLoadFailed")
      message = L("Saved layout cannot be read safely. Reset Layout to start again; the original file is preserved until then.")
    }
    native.onReveal = { [weak self] in
      guard let self else { return }
      self.observationRevision &+= 1
      self.inventoryService.cancelSourceRead()
      self.cancelPanelWatch()
      self.concealed = false
      self.resetUnsafeScans()
      self.visibleMirrors.removeAll()
      self.offscreenMenuBarKeys.removeAll()
      self.hiddenSourceRepairs.removeAll()
      self.lastCompleteStatusWindows = nil
      self.waitingForDisplayInventory = false
      self.rankedDisplayCandidate = nil
      self.rankedDisplayScans = 0
      if self.nativeSetupMessage != nil { self.nativeSetupMessage = nil }
      if !self.nativeItemStates.isEmpty { self.nativeItemStates = [:] }
    }
    native.onExternalReveal = { [weak self] in
      self?.recordReveal(.userReveal)
      self?.observationRevision &+= 1
      self?.cancelPanelWatch()
      self?.discardDeferredPlacements()
      self?.pendingMenuBarOrder = nil
      self?.attemptedLaunchRestore = true
      self?.reapplyNotBefore = nil
      self?.restoreAfterResume = false
      self?.operationTask?.cancel()
    }
    native.onSessionSuspend = { [weak self] reason in self?.environmentChanged(reason) }
    native.onMenuBarRowChange = { [weak self] in
      guard let self, self.concealed || self.native.isConcealed || self.applyingFullLayout else { return }
      self.revalidateDisplayInventory(rowChangedDuringScan: true)
    }
  }

  private var layoutAvailable: Bool {
    permissionGranted && layoutReadiness != .unavailable && !recoveryRequired
      && !waitingForDisplayInventory && !sessionSuspended
  }
  var canApplyLayout: Bool { layoutAvailable && !busy && !observingMenu }
  var canEdit: Bool { canApplyLayout && scanComplete }

  /// A cached proxy can request a fresh check. Only the native preparation
  /// scan can authorize moving or clicking its source.
  func canActivate(_ item: ClassifiedSourceItem) -> Bool {
    guard permissionGranted, !recoveryRequired, !sessionSuspended, !busy, !observingMenu,
      isManageable(item), let key = item.identity.persistentKey,
      layout.items.contains(where: { $0.id == key && $0.placement == .dropdown }),
      let current = liveItem(key) else { return false }
    return NativeMenuBarController.preservesSourceIdentity(original: item, current: current)
  }
  func canEditPlacement(_ key: String) -> Bool {
    layoutAvailable && scanComplete && !observingMenu
      && (!busy || (placementOperationRunning && operationTask?.isCancelled == false))
      && !pendingPlacementKeys.contains(key)
  }

  func canChoosePlacement(for saved: SavedItem) -> Bool {
    let bundle = Self.bundle(ofKey: saved.id)
    guard bundle != ownBundle, !bundle.hasPrefix("com.apple.") else { return false }
    if let live = liveItem(saved.id) { return isManageable(live) }
    return !inventory.isUnresolved(saved.id, bundle: bundle)
  }

  let ownBundle = Bundle.main.bundleIdentifier ?? "io.github.mahenzon.TrayNook.dev"
  var dropdownItems: [ClassifiedSourceItem] {
    layout.items.compactMap { $0.placement == .dropdown ? liveItem($0.id) : nil }
  }

  /// Saved identities are `bundle` or `bundle#discriminator`; see IdentityAssessor.
  nonisolated static func bundle(ofKey key: String) -> String {
    String(key.prefix { $0 != "#" })
  }

  func liveItem(_ key: String) -> ClassifiedSourceItem? {
    inventory[key]
  }

  func isManageable(_ item: ClassifiedSourceItem) -> Bool {
    guard let bundle = item.observation.bundleIdentifier, let key = item.identity.persistentKey,
      bundle != ownBundle, !bundle.hasPrefix("com.apple."),
      let current = liveItem(key), current.manageability.status != .protected else { return false }
    return item.manageability.status != .protected
  }

  /// Siblings of one app are named by their runtime AX text for display only.
  func name(for key: String) -> String {
    let bundle = Self.bundle(ofKey: key)
    let observation = liveItem(key)?.observation
    let appName = observation?.applicationName
      ?? applicationIcons.applicationURL(for: bundle)?
        .deletingPathExtension().lastPathComponent ?? bundle
    guard key != bundle else { return appName }
    let metadata = observation?.metadata
    let detail = [metadata?.label, metadata?.title, metadata?.help]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty && $0.count <= 40 }
    return "\(appName) · \(detail ?? String(key.dropFirst(bundle.count + 1)))"
  }

  func icon(for key: String) -> NSImage {
    let bundle = Self.bundle(ofKey: key)
    return applicationIcons.icon(bundle: bundle, systemSymbol: Self.systemSymbol(forKey: key))
  }

  func invalidateApplicationIcons() {
    applicationIcons.invalidateAll()
    objectWillChange.send()
  }

  static func systemSymbol(forKey key: String) -> String? {
    guard key.hasPrefix("com.apple.") else { return nil }
    return PreviewLabel.systemItem(for: key)?.symbol ?? (key.contains("#") ? "menubar.rectangle" : nil)
  }

  /// Capture the real menu-bar pixels of every dropdown item that is onscreen
  /// right now: at launch and during Apply (all revealed), and while one item
  /// is promoted. Hidden items keep their last capture. Without Screen
  /// Recording the cache is cleared and views fall back to app icons.
  func refreshProxyImages(showGlyphs: Bool = ProxyImageCapture.prefersGlyphs,
    authorized: Bool = ProxyImageCapture.isAuthorized,
    readWindows: (() -> [NativeMenuBarController.StatusWindow])? = nil,
    capture: (UInt32, ItemFrame, ProxyImage?) -> ProxyImage? = ProxyImageCapture.capture) {
    if authorized != screenRecordingGranted { screenRecordingGranted = authorized }
    guard showGlyphs, authorized else {
      if !proxyImages.isEmpty { proxyImages = [:] }
      return
    }
    // Never interleave window-list reads and captures with a native operation.
    guard !busy, !native.isBusy else { return }
    var next = proxyImages
    if !next.isEmpty {
      let dropdownKeys = Set(layout.items.lazy.filter { $0.placement == .dropdown }.map(\.id))
      for key in proxyImages.keys where !dropdownKeys.contains(key) { next.removeValue(forKey: key) }
    }
    var changed = next.count != proxyImages.count
    for (key, window) in native.proxyCaptureWindows(for: dropdownItems, readWindows: readWindows) {
      guard let captured = capture(window.binding.id, window.frame, next[key])
      else { continue }
      next[key] = captured
      changed = true
    }
    if changed { proxyImages = next }
  }

  func requestScreenRecording() {
    ProxyImageCapture.request()
    message = L("After granting Screen Recording, quit and reopen TrayNook so macOS applies it.")
  }

  func openScreenRecordingSettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }

  func isClipped(_ saved: SavedItem) -> Bool {
    guard saved.placement == .menuBar, let item = liveItem(saved.id) else { return false }
    return nativeItemStates[item.observation.runtimeID]?.isClipped == true
  }

  func status(for saved: SavedItem) -> String {
    if pendingPlacementKeys.contains(saved.id) { return L("Saved · Moving…") }
    if deferredPlacements.requests[saved.id] != nil {
      return deferredPlacements.paused ? L("Saved · Paused") : L("Saved · Waiting for idle input")
    }
    if placementOperationRunning, !pendingPlacementKeys.contains(saved.id),
      let status = placementStatuses[saved.id] { return status }
    guard let item = liveItem(saved.id) else {
      let bundle = Self.bundle(ofKey: saved.id)
      if inventory.isUnresolved(saved.id, bundle: bundle) {
        return L("Multiple items — kept visible")
      }
      return applicationIcons.applicationURL(for: bundle) == nil
        ? L("App not found") : L("Not running")
    }
    if !isManageable(item) { return L("Protected — kept visible") }
    if isClipped(saved) {
      return L("Offscreen — menu bar is full")
    }
    if placementMismatch(saved) {
      if saved.placement == .menuBar { return L("Still hidden. Retry the move to Menu Bar.") }
      return L("Currently in Menu Bar — retry placement")
    }
    if saved.placement != .menuBar && concealed {
      return saved.placement == .dropdown ? L("Hidden — available in dropdown") : L("Hidden")
    }
    return L("Running")
  }

  /// Presentation reads the last inventory inspection; actions validate live geometry.
  func observedBoundarySide(of item: ClassifiedSourceItem) -> Bool? {
    if !concealed && !native.hasVisibleBoundary { return false }
    return nativeItemStates[item.observation.runtimeID]?.behindBoundary
  }

  func start() {
    observeApplicationChanges()
    refresh()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled, let self else { return }
        if !self.busy && !self.observingMenu { self.refresh(showProgress: false) }
      }
    }
  }

  func stop() {
    observationRevision &+= 1
    pendingMenuBarOrder = nil
    pollTask?.cancel(); pollTask = nil; cancelScan(); operationTask?.cancel(); cancelPanelWatch()
    recoveryScheduler.cancel()
    inventoryService.shutdown()
    runningApplicationsObservation = nil
    for observer in applicationObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    applicationObservers.removeAll()
    native.remove()
  }

  func refresh(invalidateIcons: Bool = false, showProgress: Bool = true) {
    if invalidateIcons {
      observationRevision &+= 1
      invalidateApplicationIcons()
    }
    refreshInventory(showProgress: showProgress, followUpIfRunning: invalidateIcons)
  }

  private func refreshInventory(showProgress: Bool, followUpIfRunning: Bool) {
    guard !busy, !sessionSuspended, !observingMenu else { return }
    if scanTask != nil || scanning {
      // A lifecycle or manual request needs a scan that started after the request.
      if followUpIfRunning { pendingRefreshShowsProgress = (pendingRefreshShowsProgress ?? false) || showProgress }
      return
    }
    if showProgress { scanning = true }
    scanGeneration += 1
    let generation = scanGeneration
    let service = inventoryService
    scanTask = Task { [weak self] in
      defer {
        if let self, self.scanGeneration == generation {
          if self.scanning { self.scanning = false }
          self.scanTask = nil
          if let showProgress = self.pendingRefreshShowsProgress {
            self.pendingRefreshShowsProgress = nil
            self.refresh(showProgress: showProgress)
          }
        }
      }
      guard let snapshot = await service.poll() else {
        guard !Task.isCancelled, let self, self.scanGeneration == generation else { return }
        if self.concealed { await self.handleSlowInventory() }
        else {
          self.scanComplete = false
          self.message = NativeMenuActionError.inventoryUnavailable.localizedDescription
        }
        return
      }
      guard !Task.isCancelled, let self, self.pendingRefreshShowsProgress == nil else { return }
      let accepted = await self.acceptLatest(snapshot)
      guard !Task.isCancelled, self.scanGeneration == generation else { return }
      if self.scanning { self.scanning = false }
      guard accepted, self.pendingRefreshShowsProgress == nil else { return }
      if self.takeLayoutRecovery(inputIsIdle: NativeMenuBarController.physicalInputIsIdle(recentMovement: true)) {
        modelLog.notice("re-applying the saved layout after a temporary reveal")
        self.resumeLayout()
      } else if self.deferredPlacements.isWaiting && self.canEdit {
        self.resumeDeferredPlacements()
      } else if !self.attemptedLaunchRestore && self.canApplyLayout && !self.dropdownShown {
        self.attemptedLaunchRestore = true
        if self.layout.items.contains(where: { $0.placement != .menuBar }) {
          self.launchRestoreRunning = true
          self.resumeLayout()
        } else {
          modelLog.notice("settings: nothing hidden in the saved layout")
          self.showSettings?() // nothing to hide yet: let the user arrange
        }
      }
    }
  }

  private func cancelScan() {
    scanGeneration += 1
    scanTask?.cancel()
    inventoryService.cancelPoll()
    pendingRefreshShowsProgress = nil
    scanTask = nil
    if scanning { scanning = false }
  }

  func handleSlowInventory() async {
    guard scanTask != nil else { return }
    await verifyConcealmentDuringInventoryFailure(.discoveryDeadline)
  }

  private static var unverifiedInventoryRevealMessage: String {
    L("Menu-bar inventory could not be verified. Items are revealed until a fresh scan completes.")
  }

  private func verifyConcealmentDuringInventoryFailure(_ failure: DiagnosticHistory.InventoryFailure,
    inspectionRefusal: DiagnosticHistory.NativeInspectionFailure? = nil) async {
    let requiringScan = failure == .discoveryDeadline
    guard !Task.isCancelled, (!requiringScan || scanTask != nil), concealed, !busy else { return }
    let generation = scanGeneration
    let revision = observationRevision
    let baseline = lastCompleteStatusWindows
    scanComplete = false
    func isCurrent() -> Bool {
      !Task.isCancelled && (!requiringScan || scanTask != nil) && concealed && !busy
        && generation == scanGeneration && revision == observationRevision
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
    var current: [StatusWindowState]?
    if permissionGranted, unsafeScans == 0, let baseline, !baseline.isEmpty {
      current = await inventoryService.readSources(until: deadline)
    }
    guard isCurrent() else { return }
    var refusal = Self.concealmentRefusal(lastVerified: baseline, current: current,
      unsafeScans: unsafeScans, sources: items)
    var geometry = refusal == .geometryChanged
      ? Self.concealmentGeometry(baseline, current, sources: items) : nil
    // Both targeted reads can straddle a relayout. Only a horizontal
    // shift with every owner and visibility bit intact merits one more
    // full read. Keep the original deadline, baseline and refusal rules.
    if inspectionRefusal?.refusal == .visibilityChanged, geometry?.change == .horizontal,
      !waitingForDisplayInventory, currentAccessibilityPermission(),
      ContinuousClock.now.advanced(by: .milliseconds(80)) < deadline {
      do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
      guard isCurrent() else { return }
      if currentAccessibilityPermission() {
        current = await inventoryService.readSources(until: deadline)
        guard isCurrent() else { return }
        refusal = Self.concealmentRefusal(lastVerified: baseline, current: current,
          unsafeScans: unsafeScans, sources: items)
        geometry = refusal == .geometryChanged
          ? Self.concealmentGeometry(baseline, current, sources: items) : nil
      }
    }
    let granted = currentAccessibilityPermission()
    if permissionGranted != granted { permissionGranted = granted }
    if granted, waitingForDisplayInventory {
      rankedDisplayCandidate = nil
      message = NativeMenuActionError.inventoryUnavailable.localizedDescription
      return
    }
    let cause = granted ? failure : .permissionDenied
    let description = switch cause {
    case .discoveryDeadline: "discovery exceeded 3 s"
    case .staleSnapshot: "inventory snapshot older than 3 s"
    case .nativeInspectionUnavailable: "native window inspection unavailable"
    case .permissionDenied: "accessibility permission denied"
    case .scanIncomplete: "accessibility scan incomplete"
    }
    if granted, refusal == nil {
      message = NativeMenuActionError.inventoryUnavailable.localizedDescription
      modelLog.notice("\(description, privacy: .public) with verified native visibility; keeping items concealed")
      return
    }
    revealForInventoryRecovery(.inventoryUnavailable(cause, inspectionRefusal: granted ? inspectionRefusal : nil,
      concealmentRefusal: granted ? refusal : nil, geometry: granted ? geometry : nil))
    if !granted {
      message = L("Grant Accessibility to discover and organize menu-bar items.")
    } else if failure == .discoveryDeadline {
      message = L("Discovery is taking too long. Items are revealed until a fresh scan completes.")
    } else {
      message = Self.unverifiedInventoryRevealMessage
    }
    modelLog.error("revealed: \(description, privacy: .public)")
  }

  static func canRetainConcealment(lastVerified: [StatusWindowState]?, current: [StatusWindowState]?,
    unsafeScans: Int, sources: [ClassifiedSourceItem] = []) -> Bool {
    concealmentRefusal(lastVerified: lastVerified, current: current, unsafeScans: unsafeScans, sources: sources) == nil
  }

  /// The first geometry refusal can mask a later visibility or ownership change.
  /// Summarize the entire comparison without persisting frames or identifiers.
  private static func concealmentGeometry(_ baseline: [StatusWindowState]?, _ current: [StatusWindowState]?,
    sources: [ClassifiedSourceItem]) -> DiagnosticHistory.ConcealmentGeometry? {
    guard let baseline, let current, baseline.count == current.count else { return nil }
    let changes = zip(baseline, current).filter { $0 != $1 }
    let controls = Set(sources.filter { $0.observation.bundleIdentifier == "com.apple.controlcenter" }
      .map(\.observation.processIdentifier))
    let change: DiagnosticHistory.ConcealmentGeometry.Change
    if changes.contains(where: { $0.windowIdentifier != $1.windowIdentifier
      || $0.processIdentifier != $1.processIdentifier || $0.isOnscreen != $1.isOnscreen }) {
      change = .identityOrVisibility
    } else if changes.contains(where: { $0.menuBarRow != $1.menuBarRow || $0.frame.y != $1.frame.y
      || $0.frame.height != $1.frame.height || $0.frame.width != $1.frame.width }) {
      change = .otherGeometry
    } else {
      change = .horizontal
    }
    return .init(change: change, changedWindows: changes.count,
      includesOnscreen: changes.contains { $0.isOnscreen || $1.isOnscreen },
      controlCenterOnly: changes.allSatisfy { controls.contains($0.processIdentifier) && controls.contains($1.processIdentifier) },
      exceedsOnePoint: changes.contains { abs($0.frame.x - $1.frame.x) > 1 })
  }

  /// Diagnose the same full-window comparison that authorizes retention. A targeted
  /// inspection and this fallback can disagree for entirely different reasons.
  static func concealmentRefusal(lastVerified: [StatusWindowState]?, current: [StatusWindowState]?,
    unsafeScans: Int, sources: [ClassifiedSourceItem] = []) -> DiagnosticHistory.ConcealmentRefusal? {
    guard unsafeScans == 0 else { return .unsafeGeometry }
    guard let lastVerified, !lastVerified.isEmpty else { return .baselineUnavailable }
    guard let current, !current.isEmpty else { return .sourcesUnavailable }
    guard Set(current.map(\.windowIdentifier)).count == current.count,
      current.allSatisfy({ $0.processIdentifier > 0 && $0.windowIdentifier > 0 && $0.frame.isUsable })
    else { return .invalidSources }
    guard current.count == lastVerified.count else { return .windowSetChanged }
    var toleratedShift = false
    for (old, new) in zip(lastVerified, current) where old != new {
      if old.windowIdentifier != new.windowIdentifier { return .windowSetChanged }
      if old.processIdentifier != new.processIdentifier { return .ownerChanged }
      if old.isOnscreen != new.isOnscreen { return .visibilityChanged }
      // Control Center may round a hidden status window's horizontal position
      // while changing extras. Keep the original baseline and check every peer.
      guard !toleratedShift, !old.isOnscreen, old.menuBarRow == nil, new.menuBarRow == nil,
        old.frame.isUsable, abs(old.frame.x - new.frame.x) <= 1, old.frame.y == new.frame.y,
        old.frame.width == new.frame.width, old.frame.height == new.frame.height else { return .geometryChanged }
      let matches = sources.filter { $0.observation.statusWindowIdentifier == old.windowIdentifier }
      guard matches.count == 1, let item = matches.first, item.manageability.status == .protected,
        item.observation.bundleIdentifier == "com.apple.controlcenter",
        item.observation.processIdentifier == old.processIdentifier, item.observation.role == "AXMenuBarItem",
        item.observation.isOnscreen == false, let frame = item.observation.frame,
        NativeMenuBarController.selectedReturnFrameMatches(frame, window: old.frame) else { return .geometryChanged }
      toleratedShift = true
    }
    return nil
  }

  private func canRetainConcealmentDuringAXTimeout(_ snapshot: InventorySnapshot) -> Bool {
    guard unsafeScans == 0, let lastVerified = lastCompleteStatusWindows, !lastVerified.isEmpty,
      let current = snapshot.statusWindows, !current.isEmpty, let failures = snapshot.timedOutOwners,
      Set(lastVerified.map(\.windowIdentifier)).count == lastVerified.count,
      Set(current.map(\.windowIdentifier)).count == current.count else { return false }
    func isAllowedVisibleChange(_ window: StatusWindowState, in sources: [ClassifiedSourceItem]) -> Bool {
      guard window.isOnscreen else { return false }
      if let failure = failures.first(where: { $0.processIdentifier == window.processIdentifier }) {
        let earlier = lastVerified.filter { $0.processIdentifier == failure.processIdentifier }
        let saved = layout.items.filter { Self.bundle(ofKey: $0.id) == failure.bundleIdentifier }
        return earlier.isEmpty || (earlier.allSatisfy(\.isOnscreen) && !saved.isEmpty
          && saved.allSatisfy { $0.placement == .menuBar })
      }
      // Another app can add, resize or remove a visible icon during the outage.
      // Require its own AX binding on the corresponding side of the diff. A
      // visible sibling must not change the identity of a saved hidden item.
      let matches = sources.filter { $0.observation.statusWindowIdentifier == window.windowIdentifier }
      guard matches.count == 1, let item = matches.first, let bundle = item.observation.bundleIdentifier,
        item.observation.role == "AXMenuBarItem", item.observation.isOnscreen == true,
        item.observation.processIdentifier == window.processIdentifier,
        item.identity.persistentKey != nil, let frame = item.observation.frame, frame.isUsable,
        frame.x < window.frame.maxX, frame.maxX > window.frame.x,
        frame.y < window.frame.maxY, frame.maxY > window.frame.y else { return false }
      return !layout.items.contains { $0.placement != .menuBar && Self.bundle(ofKey: $0.id) == bundle }
    }

    let previousByID = Dictionary(uniqueKeysWithValues: lastVerified.map { ($0.windowIdentifier, $0) })
    let currentIDs = Set(current.map(\.windowIdentifier))
    guard lastVerified.allSatisfy({ currentIDs.contains($0.windowIdentifier) || isAllowedVisibleChange($0, in: items) })
    else { return false }
    // Visible icons can shift the row during an AX timeout. Offscreen windows
    // must keep their size and ownership and may only move farther left.
    return current.allSatisfy { window in
      guard window.processIdentifier > 0, window.windowIdentifier > 0, window.frame.isUsable else { return false }
      guard let original = previousByID[window.windowIdentifier] else {
        return isAllowedVisibleChange(window, in: snapshot.items)
      }
      return original.processIdentifier == window.processIdentifier && original.isOnscreen == window.isOnscreen
        && original.frame.y == window.frame.y && original.frame.height == window.frame.height
        && (original.frame.width == window.frame.width || isAllowedVisibleChange(window, in: snapshot.items))
        && (original.isOnscreen || window.frame.x <= original.frame.x)
    }
  }

  struct PreparedInventory {
    let observed: [ClassifiedSourceItem]
    let statusWindows: [StatusWindowState]?
    var changes: [KeyedChange]
    let known: Set<String>
    let hidden: Set<String>
  }

  /// Explicit native operations retain their synchronous fresh inspection.
  func accept(_ snapshot: InventorySnapshot) {
    observationRevision &+= 1
    guard let prepared = prepareInventory(snapshot) else { return }
    applyInventory(prepared, inspection: native.inspect(prepared.observed))
  }

  /// Polling suspends for metadata without blocking scrolling or native actions.
  @discardableResult func acceptLatest(_ snapshot: InventorySnapshot) async -> Bool {
    observationRevision &+= 1
    guard !busy, !Task.isCancelled, !sessionSuspended else { return false }
    guard Date().timeIntervalSince(snapshot.capturedAt) <= 3 else {
      recordInventoryDiagnostic(snapshot)
      scanComplete = false
      if concealed { await verifyConcealmentDuringInventoryFailure(.staleSnapshot) }
      else { message = NativeMenuActionError.inventoryUnavailable.localizedDescription }
      return false
    }
    guard let prepared = prepareInventory(snapshot, publishCompletion: false) else { return true }
    let revision = observationRevision
    let generation = scanGeneration
    let result = await InventoryService.inspect(isCurrent: {
      concealed && !busy && revision == observationRevision && generation == scanGeneration
        && Date().timeIntervalSince(snapshot.capturedAt) <= 3
    }, read: { await native.inspectLatest(prepared.observed) })
    guard !Task.isCancelled,
      !busy, revision == observationRevision, generation == scanGeneration else { return false }
    guard currentAccessibilityPermission() else {
      accept(InventorySnapshot(capturedAt: Date(), permission: .denied, completeness: .incomplete,
        items: [], warnings: [], metrics: snapshot.metrics))
      return true
    }
    let geometryUnavailable = L("Menu-bar geometry could not be verified. Items are revealed; the saved layout is applied again shortly.")
    let inventoryUnavailable = NativeMenuActionError.inventoryUnavailable.localizedDescription
    let isFresh = Date().timeIntervalSince(snapshot.capturedAt) <= 3
    guard case .success(let inspection) = result, isFresh else {
      scanComplete = false
      if concealed {
        if isFresh, case .failure(let refusal) = result {
          await verifyConcealmentDuringInventoryFailure(.nativeInspectionUnavailable, inspectionRefusal: refusal)
        } else {
          await verifyConcealmentDuringInventoryFailure(.staleSnapshot)
        }
      } else {
        message = inventoryUnavailable
      }
      return false
    }
    if message == geometryUnavailable || message == inventoryUnavailable
      || message == Self.unverifiedInventoryRevealMessage || message == Self.waitingForRecovery
      || message == Self.waitingForInventory { message = nil }
    let readiness = snapshot.layoutReadiness
    if layoutReadiness != readiness { layoutReadiness = readiness }
    applyInventory(prepared, inspection: inspection)
    return true
  }

  private func prepareInventory(_ snapshot: InventorySnapshot, publishCompletion: Bool = true) -> PreparedInventory? {
    guard !sessionSuspended else { return nil }
    let displayRevision = displayChangeRevision
    native.noteInventory(snapshot)
    // This scan captured native windows before AX discovered the new row.
    guard displayRevision == displayChangeRevision else { return nil }
    let firstSnapshot = !hasAcceptedSnapshot
    hasAcceptedSnapshot = true
    let recordingGranted = ProxyImageCapture.isAuthorized
    if screenRecordingGranted != recordingGranted { screenRecordingGranted = recordingGranted }
    if concealed != native.isConcealed { concealed = native.isConcealed }
    guard acceptScanStatus(snapshot, firstSnapshot: firstSnapshot, publishCompletion: publishCompletion) else { return nil }
    let observed = snapshot.items.filter { $0.observation.bundleIdentifier != ownBundle }
    let watchingLayout = concealed || reapplyNotBefore != nil || recoveringLayout
    let changes = watchingLayout ? Self.keyedChanges(from: previousItems, to: observed) : []
    let known = Set(layout.items.map(\.id))
    let hidden = layout.hiddenKeys
    for change in changes where Self.rebindsProcess(change, hidden: hidden) {
      if let key = change.key, let pid = change.currentPID {
        native.adoptProcess(key: key, pid: pid)
      }
    }
    return PreparedInventory(observed: observed, statusWindows: snapshot.statusWindows,
      changes: changes, known: known, hidden: hidden)
  }

  func applyInventory(_ inventorySample: PreparedInventory, inspection: NativeMenuBarController.Inspection) {
    var prepared = inventorySample
    let observed = prepared.observed
    let known = prepared.known
    let hidden = prepared.hidden
    if scanComplete, !busy, !native.hasPendingActivation, !rankedOwners.isEmpty, !prepared.changes.isEmpty {
      prepared.excludeTerminatedRanks(previous: previousItems,
        pending: pendingPlacementKeys.union(deferredPlacements.requests.keys)) { pid, owner in
        guard let app = rankedOwners[pid], app.bundleIdentifier == owner else { return false }
        return app.isTerminated
      }
    }
    var reviewChanges = prepared.changes.filter { $0.requiresReview(hidden: hidden) }
    if waitingForDisplayInventory, inspection.expandedBoundary == nil || !reviewChanges.isEmpty,
      reviewChanges.allSatisfy({ $0.isRankedSibling && $0.windowReplaced
        && $0.change.kind != .removed && !$0.survivorsRekeyed }),
      !observed.contains(where: { item in
        inspection.items[item.observation.runtimeID]?.behindBoundary == true
          && (!isManageable(item) || !hidden.contains(item.identity.persistentKey ?? ""))
      }) {
      // Keep the old bindings until two complete scans agree on the new
      // row. If they cannot agree, fall through to explicit identity review.
      let ready = scanComplete && inspection.expandedBoundary != nil
      let candidate = ready ? rankedDisplayBindings(prepared, review: reviewChanges, inspection: inspection) : nil
      if let candidate, candidate == rankedDisplayCandidate {
        prepared.changes.removeAll { change in
          change.windowReplaced && change.key.map { candidate.windows[$0] != nil } == true
        }
        reviewChanges = prepared.changes.filter { $0.requiresReview(hidden: hidden) }
      } else {
        rankedDisplayCandidate = candidate
        if ready { rankedDisplayScans += 1 }
        if !ready || rankedDisplayScans < 3 {
          scanComplete = false
          message = NativeMenuActionError.inventoryUnavailable.localizedDescription
          return
        }
      }
    }
    rankedDisplayCandidate = nil
    rankedDisplayScans = 0
    let changes = prepared.changes
    let verifiedVisible = changes.isEmpty && hiddenSourceRepairs.isEmpty
      ? [] : Self.verifiedVisibleSourceKeys(observed, inspection: inspection)
    if nativeSetupMessage != inspection.setupMessage { nativeSetupMessage = inspection.setupMessage }
    if nativeItemStates != inspection.items { nativeItemStates = inspection.items }
    if let order = inspection.menuBarOrder, menuBarPreviewOrder != order { menuBarPreviewOrder = order }
    // Polling diff: hidden sources rebind, other additions reconcile, and
    // ambiguity affecting hidden placements stops even an ongoing recovery.
    let returning = reviewChanges.isEmpty
      ? stageMenuBarReturns(in: prepared, inspection: inspection, verifiedVisible: verifiedVisible) : []
    let triggers = changes.filter {
      $0.requiresReveal(known: known, hidden: hidden, verifiedVisible: verifiedVisible)
        && $0.key.map(returning.contains) != true
    }
    if !triggers.isEmpty {
      let needsReview = !reviewChanges.isEmpty
      let affected = (needsReview ? reviewChanges : triggers).compactMap {
        $0.change.identity?.bundleIdentifier ?? $0.change.runtimeGroup?.bundleIdentifier
      }
      if needsReview {
        reveal(cause: .identityReview, affectedBundles: affected)
        message = L("Menu-bar items changed. Review the layout before hiding again.")
      } else if !recoveringLayout {
        revealForInventoryRecovery(.identityChanged, affectedBundles: affected)
      }
      // Log each actual trigger separately so order changes cannot bury the cause.
      for change in triggers {
        modelLog.notice("inventory change: \(change.change.kind.rawValue, privacy: .public) key=\(change.key ?? "ambiguous", privacy: .public) review=\(needsReview)")
      }
    }
    if previousItems != observed {
      // Retain the original process object. A missing lookup later cannot
      // distinguish termination from an unavailable application record.
      var owners: [Int32: NSRunningApplication] = [:]
      for item in observed where item.identity.persistentKey?.contains("#w") == true
        && item.observation.bundleIdentifier?.hasPrefix("com.apple.") == false {
        let pid = item.observation.processIdentifier
        guard pid > 0, owners[pid] == nil else { continue }
        if let app = rankedOwners[pid], !app.isTerminated { owners[pid] = app }
        else { owners[pid] = NSRunningApplication(processIdentifier: pid) }
      }
      rankedOwners = owners
      previousItems = observed
    }
    if items != observed { items = observed }
    refreshProxyImages(authorized: screenRecordingGranted)
    // A protected placeholder must never add, remove or re-key saved items.
    if !recoveryRequired && scanComplete {
      let next = inventory.reconciling(layout, known: known)
      if layout != next {
        layout = next
        persist()
      }
    }
    lastCompleteStatusWindows = prepared.statusWindows
    validateConcealment(hidden: hidden) { inspection.items[$0.observation.runtimeID]?.behindBoundary }
    if concealed, let boundary = inspection.expandedBoundary, let windows = prepared.statusWindows {
      // Outside the desktop, the native side alone reports only owners we
      // concealed ourselves. A bound offscreen Menu Bar source still needs Retry.
      let offscreen = Set(observed.compactMap { item -> String? in
        guard let key = item.identity.persistentKey, known.contains(key), !hidden.contains(key),
          item.observation.isOnscreen == false,
          NativeMenuBarController.primaryBehindDivider(item, boundary: boundary, windows: windows) != nil
        else { return nil }
        return key
      })
      if offscreen != offscreenMenuBarKeys { offscreenMenuBarKeys = offscreen }
      var mirrors = NativeMenuBarController.visibleHiddenMirrors(items: observed, hidden: hidden,
        windows: windows, boundary: boundary, previous: visibleMirrors)
      if let promoted = native.pendingActivationBundleIdentifier {
        mirrors = mirrors.filter { $0.bundle != promoted }
      }
      updateVisibleMirrors(mirrors)
    }
    repairReturnedHiddenSources(changes, inspection: inspection, hidden: hidden, verifiedVisible: verifiedVisible)
    if !visibleMirrors.isEmpty { lastCompleteStatusWindows = nil }
  }

  private func updateVisibleMirrors(_ mirrors: Set<NativeMenuBarController.StatusWindowBinding>) {
    guard mirrors != visibleMirrors else { return }
    let newlyVisible = Set(mirrors.compactMap(\.bundle)).subtracting(visibleMirrorKeys)
    visibleMirrors = mirrors
    guard !newlyVisible.isEmpty else { return }
    modelLog.notice("Visible copy of \(newlyVisible.count) hidden items on another display; refreshing the divider")
    native.refreshConcealedMirrors()
  }

  // A protected timeout for another app need not reveal the section. Dispatch
  // still waits for a complete scan, verified display geometry and closed menus.
  private func stageMenuBarReturns(in prepared: PreparedInventory,
    inspection: NativeMenuBarController.Inspection, verifiedVisible: Set<String>) -> Set<String> {
    guard concealed, layoutReadiness != .unavailable, !recoveryRequired,
      inspection.expandedBoundary != nil else { return [] }
    let candidates = prepared.changes.filter { change in
      guard change.isSourceReturn, let key = change.key else { return false }
      return prepared.known.contains(key) && !prepared.hidden.contains(key)
        && !verifiedVisible.contains(key) && deferredPlacements.requests[key] == nil
    }
    guard !candidates.isEmpty else { return [] }
    let current = InventoryIndex(prepared.observed)
    var returns = Set<String>()
    for change in candidates {
      guard let key = change.key, let item = current[key],
        item.observation.runtimeID == change.change.currentRuntimeID else { continue }
      guard NativeMenuBarController.isOffscreenReturn(item, boundary: inspection.expandedBoundary,
        windows: prepared.statusWindows) else {
        // A recreated primary may settle before its mirror. Remember the
        // exact window briefly, without authorizing a move across a visible copy.
        if change.windowReplaced, !waitingForDisplayInventory, hiddenSourceRepairs[key] == nil,
          item.observation.isOnscreen == false,
          NativeMenuBarController.primaryBehindDivider(item, boundary: inspection.expandedBoundary,
            windows: prepared.statusWindows) != nil,
          !NativeMenuBarController.visibleHiddenMirrors(items: [item], hidden: [key],
            windows: prepared.statusWindows, boundary: inspection.expandedBoundary).isEmpty {
          hiddenSourceRepairs[key] = HiddenSourceRepair(source: item, toHidden: false,
            awaitingVisibilityUntil: Date().addingTimeInterval(7))
        }
        continue
      }
      if change.change.kind == .runtimeMetadataChanged, let pending = hiddenSourceRepairs[key] {
        // AX follows the active display's mirror. Keep the retry budget, and
        // reject an unexplained window swap during an existing repair.
        guard waitingForDisplayInventory, !pending.toHidden,
          NativeMenuBarController.preservesSourceIdentity(original: pending.source, current: item) else { continue }
        hiddenSourceRepairs[key]?.source = item
      } else {
        hiddenSourceRepairs[key] = HiddenSourceRepair(source: item, toHidden: false)
      }
      returns.insert(key)
    }
    if !returns.isEmpty {
      modelLog.notice("keeping the divider expanded for \(returns.count) returning Menu Bar items")
    }
    return returns
  }

  func repairReturnedHiddenSources(_ changes: [KeyedChange], inspection: NativeMenuBarController.Inspection,
    hidden: Set<String>, verifiedVisible: Set<String>, now: Date = Date()) {
    guard concealed, !recoveryRequired, !changes.isEmpty || !hiddenSourceRepairs.isEmpty else { return }
    for (key, repair) in hiddenSourceRepairs {
      guard let item = liveItem(key), hidden.contains(key) == repair.toHidden else {
        hiddenSourceRepairs.removeValue(forKey: key)
        continue
      }
      if repair.toHidden {
        if !isManageable(item) || !repair.matches(item) {
          hiddenSourceRepairs.removeValue(forKey: key)
        } else if let deadline = repair.awaitingVisibilityUntil {
          if now >= deadline { hiddenSourceRepairs.removeValue(forKey: key) }
          else if verifiedVisible.contains(key) { hiddenSourceRepairs[key]?.awaitingVisibilityUntil = nil }
        } else if inspection.items[item.observation.runtimeID]?.behindBoundary == true {
          hiddenSourceRepairs.removeValue(forKey: key)
        }
      } else if verifiedVisible.contains(key) {
        hiddenSourceRepairs.removeValue(forKey: key)
      } else if let deadline = repair.awaitingVisibilityUntil {
        if now >= deadline || !repair.matches(item) {
          hiddenSourceRepairs.removeValue(forKey: key)
        } else if scanComplete, NativeMenuBarController.isOffscreenReturn(item,
          boundary: inspection.expandedBoundary, windows: lastCompleteStatusWindows) {
          hiddenSourceRepairs[key]?.awaitingVisibilityUntil = nil
        }
      } else if !repair.matches(item) || repair.exhausted
        || !NativeMenuBarController.isOffscreenReturn(item, boundary: inspection.expandedBoundary,
          windows: lastCompleteStatusWindows) {
        revealForInventoryRecovery(.identityChanged, affectedBundles: [Self.bundle(ofKey: key)])
        return
      }
    }
    for key in Self.returnedHiddenKeys(changes, hidden: hidden) {
      guard hiddenSourceRepairs[key] == nil, let item = liveItem(key), isManageable(item),
        let id = item.observation.statusWindowIdentifier, id > 0 else { continue }
      // WindowServer can publish an offscreen window before the application
      // orders it in. Watch that window for two normal polling intervals.
      hiddenSourceRepairs[key] = HiddenSourceRepair(source: item,
        awaitingVisibilityUntil: verifiedVisible.contains(key) ? nil : now.addingTimeInterval(7))
    }
    guard canApplyLayout, !dropdownShown, !native.hasPendingActivation else { return }
    for key in hiddenSourceRepairs.keys.sorted() {
      guard let repair = hiddenSourceRepairs[key], repair.canAttempt(now: now),
        repair.toHidden ? verifiedVisible.contains(key) : scanComplete else { continue }
      enqueuePlacement(key, automatic: true)
    }
  }

  private func resetUnsafeScans() {
    unsafeScans = 0
    previousMisplacements.removeAll()
  }

  // The destination is saved before the native move. Only the exact source
  // awaiting that explicit move is still allowed on its previous side.
  private func awaitingMenuBarMove(_ item: ClassifiedSourceItem) -> Bool {
    guard let key = item.identity.persistentKey, !automaticPlacementKeys.contains(key),
      let request = pendingPlacements[key] ?? deferredPlacements.requests[key],
      request.destination == .menuBar, isManageable(item) else { return false }
    return request.matches(item, destination: layout.items.first { $0.id == key }?.placement)
  }

  func validateConcealment(hidden: Set<String>? = nil, using side: (ClassifiedSourceItem) -> Bool?) {
    guard concealed else { resetUnsafeScans(); return }
    let hidden = hidden ?? layout.hiddenKeys
    // Sample each source once: re-reading changing geometry can disagree with the decision.
    var misplaced = Set<MisplacedSource>()
    var affected: [String] = []
    let unsafe = items.compactMap { item -> String? in
      let behind = side(item)
      guard behind != false else { return nil }
      let assigned = item.identity.persistentKey.map(hidden.contains) == true && isManageable(item)
      guard behind == nil || (!assigned && !awaitingMenuBarMove(item)) else { return nil }
      if let bundle = item.observation.bundleIdentifier { affected.append(bundle) }
      if behind == true { misplaced.insert(MisplacedSource(item.observation)) }
      let frame = item.observation.frame.map { "\($0.x),\($0.y) \($0.width)x\($0.height)" } ?? "no frame"
      return "\(item.identity.persistentKey ?? "nil")[\(frame) on=\(String(describing: item.observation.isOnscreen))] behind=\(String(describing: behind)) assigned=\(assigned)"
    }
    guard !unsafe.isEmpty else {
      resetUnsafeScans()
      waitingForDisplayInventory = false
      return
    }
    if waitingForDisplayInventory, misplaced.isEmpty {
      resetUnsafeScans()
      scanComplete = false
      message = NativeMenuActionError.inventoryUnavailable.localizedDescription
      return
    }
    // Two unrelated observations cannot confirm a misplaced source. Bound
    // the wait for unstable windows with the usual temporary recovery.
    let confirmed = previousMisplacements.intersection(misplaced)
    previousMisplacements = misplaced
    unsafeScans += 1
    guard !confirmed.isEmpty || unsafeScans >= (misplaced.isEmpty ? 2 : 3) else {
      modelLog.notice("unsafe, waiting for confirmation: \(unsafe.joined(separator: " ; "), privacy: .public)")
      return
    }
    modelLog.error("revealed: unsafe items: \(unsafe.joined(separator: " ; "), privacy: .public)")
    if !confirmed.isEmpty {
      reveal(cause: .identityReview, affectedBundles: confirmed.compactMap(\.bundle).sorted())
      message = L("An unassigned or protected item is behind the separator. Items have been revealed.")
    } else {
      revealForInventoryRecovery(.geometryUnavailable, affectedBundles: affected)
      if reapplyNotBefore != nil { reapplyNotBefore = Date().addingTimeInterval(3) }
      message = L("Menu-bar geometry could not be verified. Items are revealed; the saved layout is applied again shortly.")
    }
  }

  private static var waitingForRecovery: String {
    L("Some apps did not respond. Items are revealed until a complete scan succeeds.")
  }

  private static var waitingForInventory: String {
    L("Some apps did not respond. Items are revealed; retry when those apps respond.")
  }

  func acceptScanStatus(_ snapshot: InventorySnapshot, firstSnapshot: Bool = false,
    publishCompletion: Bool = true) -> Bool {
    guard !sessionSuspended else { return false }
    recordInventoryDiagnostic(snapshot)
    let wasConcealed = concealed
    let wasGranted = permissionGranted
    let wasComplete = scanComplete
    let granted = snapshot.permission == .granted
    let readiness = snapshot.layoutReadiness
    let usable = readiness != .unavailable
    if readiness != .complete { rankedDisplayCandidate = nil }
    if permissionGranted != granted { permissionGranted = granted }
    // Polling must finish native inspection before re-enabling edits after recovery.
    if publishCompletion || layoutReadiness != readiness {
      let next = publishCompletion ? readiness : .unavailable
      if layoutReadiness != next { layoutReadiness = next }
    }
    if usable {
      incompleteScans = 0
      if !wasGranted && !recoveryRequired { message = nil }
      return true
    }
    if permissionGranted, concealed, waitingForDisplayInventory {
      incompleteScans = 0
      message = NativeMenuActionError.inventoryUnavailable.localizedDescription
      return false
    }
    // Keep the section concealed while WindowServer can verify native visibility.
    if permissionGranted, concealed, !busy,
      Date().timeIntervalSince(snapshot.capturedAt) <= 3,
      (Self.canRetainConcealment(lastVerified: lastCompleteStatusWindows,
        current: snapshot.statusWindows, unsafeScans: unsafeScans, sources: items)
        || canRetainConcealmentDuringAXTimeout(snapshot)) {
      incompleteScans = 0
      if wasComplete { modelLog.notice("incomplete scan with verified native visibility; keeping items concealed") }
      return false
    }
    // One app answering Accessibility late (a launching app, a busy main
    // thread) makes a scan incomplete every few minutes on a crowded bar.
    // Nothing moved, so the section stays hidden through a few such scans;
    // the next complete scan diffs against the last complete one.
    if permissionGranted, concealed, !busy, incompleteScans < 3 {
      incompleteScans += 1
      modelLog.notice("incomplete scan \(self.incompleteScans) of 3 while concealed: \(snapshot.warnings.joined(separator: " | "), privacy: .public)")
      return false
    }
    incompleteScans = 0
    let failure: DiagnosticHistory.InventoryFailure = granted ? .scanIncomplete : .permissionDenied
    // Once recovery is waiting on AX, further incomplete polls have no native work to cancel.
    let alreadyWaiting = granted && !wasConcealed && !wasComplete
      && reapplyNotBefore != nil && !native.needsRevealCleanup
    // A preparation error must reach the operation's completion UI. Only an
    // external reveal cancels that task; failing its own scan is an error.
    if busy {
      let reason = recordConcealmentReveal(.inventoryUnavailable(failure))
      if lastReveal == operationInitialReveal {
        recordReveal(reason, failure: granted ? nil : "accessibilityDenied")
      }
      native.reveal(); concealed = false
    } else if !alreadyWaiting {
      revealForInventoryRecovery(.inventoryUnavailable(failure))
    }
    if wasConcealed || !granted {
      modelLog.error("revealed: scan permission=\(snapshot.permission.rawValue, privacy: .public) completeness=\(snapshot.completeness.rawValue, privacy: .public) warnings=\(snapshot.warnings.joined(separator: " | "), privacy: .public)")
    } else if !alreadyWaiting {
      modelLog.notice("inventory unavailable while already revealed; waiting for a complete scan")
    }
    guard !recoveryRequired else { return false }
    if !permissionGranted {
      if firstSnapshot || wasGranted { modelLog.notice("settings: accessibility not granted (first=\(firstSnapshot))"); showSettings?() }
      message = L("Grant Accessibility to discover and organize menu-bar items.")
    } else {
      message = reapplyNotBefore != nil ? Self.waitingForRecovery : Self.waitingForInventory
    }
    return false
  }

  private func recordInventoryDiagnostic(_ snapshot: InventorySnapshot) {
    let now = Date()
    let age = max(0, now.timeIntervalSince(snapshot.capturedAt))
    let complete = snapshot.permission == .granted && snapshot.completeness == .complete && age <= 3
    let reason: DiagnosticHistory.Reason? = complete ? nil
      : (snapshot.permission != .granted ? .permissionDenied
        : (snapshot.metrics.budgetExceeded ? .budgetExceeded
          : (snapshot.completeness != .complete ? .scanIncomplete : .inventoryUnavailable)))
    let protectedTimeouts = snapshot.layoutReadiness == .protectedTimeouts
    if let last = lastDiagnosticInventory, last.reason == reason, last.protectedTimeouts == protectedTimeouts,
      complete || now.timeIntervalSince(last.recordedAt) < 60 { return }
    lastDiagnosticInventory = (reason, protectedTimeouts, now)
    diagnosticHistory.record(.inventory, outcome: complete ? .completed : .deferred,
      reason: reason, metrics: snapshot.metrics, scanAgeMilliseconds: age * 1000,
      protectedTimeouts: reason == .scanIncomplete ? protectedTimeouts : nil)
  }

  @MainActor struct HiddenSourceRepair {
    var source: ClassifiedSourceItem
    var toHidden = true
    var awaitingVisibilityUntil: Date?
    private(set) var attempts = 0
    private(set) var notBefore = Date.distantPast

    func matches(_ current: ClassifiedSourceItem) -> Bool {
      NativeMenuBarController.preservesSourceIdentity(original: source, current: current)
        && source.observation.statusWindowIdentifier == current.observation.statusWindowIdentifier
    }

    mutating func takeAttempt(now: Date) -> Bool {
      // A refused source stays in its mismatch/Retry state instead of causing endless native input.
      guard canAttempt(now: now) else { return false }
      attempts += 1
      notBefore = now.addingTimeInterval(3)
      return true
    }

    var exhausted: Bool { attempts >= 3 }
    func canAttempt(now: Date) -> Bool { awaitingVisibilityUntil == nil && !exhausted && now >= notBefore }

    mutating func deferTransientFailure() { attempts = max(0, attempts - 1) }
  }

  func environmentChanged(_ reason: String) {
    let wasSuspended = sessionSuspended
    switch reason {
    case NSWorkspace.willSleepNotification.rawValue: sleeping = true
    case NSWorkspace.sessionDidResignActiveNotification.rawValue: sessionInactive = true
    case NSWorkspace.didWakeNotification.rawValue: sleeping = false
    case NSWorkspace.sessionDidBecomeActiveNotification.rawValue: sessionInactive = false
    default: break
    }
    if sessionSuspended {
      guard !wasSuspended else { return }
      recoveryScheduler.cancel()
      let shouldRestore = layout.items.contains { $0.placement != .menuBar }
        && (concealed || native.isConcealed || reapplyNotBefore != nil || !attemptedLaunchRestore
          || ((applyingFullLayout || placementOperationRunning) && operationTask?.isCancelled == false))
      cancelScan()
      reveal(cause: .environmentChange)
      restoreAfterResume = shouldRestore
      scanComplete = false
      diagnosticHistory.record(.lifecycle, outcome: .suspended)
      modelLog.notice("session suspended: \(reason, privacy: .public); waiting for wake and active session")
      return
    }
    if wasSuspended {
      let shouldRestore = restoreAfterResume
      restoreAfterResume = false
      revalidateDisplayInventory()
      if shouldRestore && !recoveryRequired { reapplyNotBefore = Date() }
      diagnosticHistory.record(.lifecycle, outcome: .resumed)
      modelLog.notice("session resumed: \(reason, privacy: .public); requesting fresh inventory")
      refresh(showProgress: false)
      return
    }
    if reason == NSWorkspace.didWakeNotification.rawValue
      || reason == NSWorkspace.sessionDidBecomeActiveNotification.rawValue { return }
    if reason == NSApplication.didChangeScreenParametersNotification.rawValue {
      revalidateDisplayInventory()
      modelLog.notice("display parameters changed; retaining concealment while inventory settles")
      return
    }
    modelLog.notice("environment changed: \(reason, privacy: .public); revealing, re-applying in 10 s")
    reveal(cause: .environmentChange)
    message = L("Display or session changed. Items are revealed; the saved layout is applied again shortly.")
    if layout.items.contains(where: { $0.placement != .menuBar }) {
      reapplyNotBefore = Date().addingTimeInterval(10)
    }
  }

  private func revalidateDisplayInventory(rowChangedDuringScan: Bool = false) {
    let shouldResumeLayout = applyingFullLayout && operationTask?.isCancelled == false
      && layout.items.contains { $0.placement != .menuBar }
    displayChangeRevision &+= 1
    observationRevision &+= 1
    if !rowChangedDuringScan { cancelScan() }
    if !native.hasPendingActivation && !(rowChangedDuringScan && canFollowActiveRow) {
      operationTask?.cancel()
    }
    pendingMenuBarOrder = nil
    lastCompleteStatusWindows = nil
    nativeItemStates = [:]
    menuBarPreviewOrder = nil
    nativeSetupMessage = nil
    resetUnsafeScans()
    incompleteScans = 0
    concealed = concealed || native.isConcealed
    waitingForDisplayInventory = concealed
    rankedDisplayCandidate = nil
    rankedDisplayScans = 0
    scanComplete = false
    if concealed {
      attemptedLaunchRestore = true
      reapplyNotBefore = nil
      message = NativeMenuActionError.inventoryUnavailable.localizedDescription
    } else if shouldResumeLayout {
      reapplyNotBefore = Date().addingTimeInterval(0.4)
    }
    scheduleRecovery(after: 0.4, displayChanged: true)
  }

  private func scheduleRecovery(after seconds: TimeInterval, displayChanged: Bool = false) {
    guard pollTask != nil, !sessionSuspended else { return }
    recoveryScheduler.schedule(after: .seconds(seconds), ready: { [weak self] in
      guard let self else { return true }
      return displayChanged || (!self.busy && !self.dropdownShown && !self.observingMenu
        && NativeMenuBarController.physicalInputIsIdle(recentMovement: true))
    }, refresh: { [weak self] in
      guard let self, displayChanged || self.reapplyNotBefore != nil
        || self.deferredPlacements.isWaiting || !self.attemptedLaunchRestore else { return }
      self.refreshInventory(showProgress: false, followUpIfRunning: false)
    })
  }

  func takeLayoutRecovery(now: Date = Date(), inputIsIdle: @autoclosure () -> Bool) -> Bool {
    guard let notBefore = reapplyNotBefore, now >= notBefore, canApplyLayout, !concealed else { return false }
    guard deferredPlacements.requests.isEmpty else { return false }
    guard !dropdownShown, inputIsIdle() else {
      scheduleRecovery(after: 0.25)
      return false
    }
    reapplyNotBefore = nil
    return true
  }

  private enum RevealCause {
    case userReveal, environmentChange, identityChanged, geometryUnavailable, identityReview, operationFailure
    case inventoryUnavailable(DiagnosticHistory.InventoryFailure,
      inspectionRefusal: DiagnosticHistory.NativeInspectionFailure? = nil,
      concealmentRefusal: DiagnosticHistory.ConcealmentRefusal? = nil,
      geometry: DiagnosticHistory.ConcealmentGeometry? = nil)
  }

  private func revealForInventoryRecovery(_ cause: RevealCause, affectedBundles: [String] = []) {
    let shouldRecover = concealed && layout.items.contains { $0.placement != .menuBar }
    // Repeated incomplete polls must not replace the event that started recovery.
    if concealed || lastReveal == nil {
      reveal(cause: cause, affectedBundles: affectedBundles, cancelLaunchRestore: false)
    } else {
      finishReveal(cancelLaunchRestore: false)
    }
    // A transient scan failure must not permanently turn off the saved layout.
    if shouldRecover { reapplyNotBefore = Date() }
  }

  func reveal() { reveal(cause: .userReveal) }

  private func reveal(cause: RevealCause, affectedBundles: [String] = [], cancelLaunchRestore: Bool = true) {
    let reason = recordConcealmentReveal(cause, affectedBundles: affectedBundles)
    recordReveal(reason, affectedBundles: affectedBundles)
    finishReveal(cancelLaunchRestore: cancelLaunchRestore)
  }

  private func recordConcealmentReveal(_ cause: RevealCause, affectedBundles: [String] = []) -> DiagnosticsReport.Reason {
    let reason: DiagnosticsReport.Reason
    let code: DiagnosticHistory.Reason
    switch cause {
    case .userReveal: (reason, code) = (.userReveal, .userReveal)
    case .environmentChange: (reason, code) = (.environmentChange, .environmentChange)
    case .inventoryUnavailable(let failure, let inspection, let refusal, let geometry):
      if concealed {
        diagnosticHistory.record(.concealment, outcome: .changed, reason: .inventoryUnavailable,
          inventoryFailure: failure, concealmentRefusal: refusal, concealmentGeometry: geometry,
          nativeInspectionFailure: inspection)
      }
      return .inventoryUnavailable
    case .identityChanged: (reason, code) = (.identityChanged, .identityChanged)
    case .geometryUnavailable: (reason, code) = (.geometryUnavailable, .geometryUnavailable)
    case .identityReview: (reason, code) = (.identityReview, .identityReview)
    case .operationFailure: (reason, code) = (.operationFailure, .operationFailure)
    }
    if concealed {
      let owner = code == .identityReview && Set(affectedBundles).count == 1 ? affectedBundles.first : nil
      diagnosticHistory.record(.concealment, outcome: .changed, reason: code, bundleIdentifier: owner)
    }
    return reason
  }

  private func finishReveal(cancelLaunchRestore: Bool) {
    pendingMenuBarOrder = nil
    cancelPanelWatch()
    if cancelLaunchRestore {
      discardDeferredPlacements()
      attemptedLaunchRestore = true
      reapplyNotBefore = nil
      restoreAfterResume = false
    }
    operationTask?.cancel(); native.reveal(); concealed = false
  }

  private func recordReveal(_ reason: DiagnosticsReport.Reason, failure: String? = nil,
    affectedBundles: [String] = [], at timestamp: Date = Date()) {
    lastReveal = DiagnosticsReport.Event(reason: reason, timestamp: timestamp,
      failure: failure, affectedBundles: affectedBundles)
  }

  private func preservingRevealReason(_ cleanup: () -> Void) {
    let original = lastReveal
    defer { lastReveal = original }
    cleanup()
  }

  private func recordOperationFailure(_ error: Error, context: String, affectedBundles: [String] = []) {
    let code: String
    switch error {
    case NativeMenuActionError.responseTimedOut: code = "responseTimedOut"
    case NativeMenuActionError.inputNotIdle: code = "inputNotIdle"
    case NativeMenuActionError.inputInterrupted: code = "inputInterrupted"
    case NativeMenuActionError.placementInterrupted: code = "placementInterrupted"
    case NativeMenuActionError.inventoryUnavailable: code = "inventoryUnavailable"
    default: code = "failed"
    }
    // Localized errors may contain item labels; copy only fixed categories.
    recordReveal(code == "inventoryUnavailable" ? .inventoryUnavailable : .operationFailure,
      failure: "\(context).\(code)", affectedBundles: affectedBundles)
  }

  func toggleConcealment() {
    if concealed { reveal(); return }
    resumeLayout()
  }

  private func resumeLayout(fromDropdown: Bool = false) {
    runLayoutOperation(recovering: true, fromDropdown: fromDropdown) { failure in
      try await self.applyAndConceal(menuBarMoves: .only([]), markFailure: failure)
    }
  }

  /// Called only after AppKit has presented the popover. Native work must never
  /// be a prerequisite for showing the gear, reading status or pressing Escape.
  func dropdownOpened() {
    dropdownShown = true
    guard !native.hasPendingActivation, !concealed, deferredPlacements.requests.isEmpty,
      reapplyNotBefore == nil, !layout.hiddenKeys.isEmpty else { return }
    guard canApplyLayout else {
      if lastReveal?.reason == .userReveal, layoutReadiness == .unavailable, permissionGranted,
        !busy, !observingMenu, !recoveryRequired, !waitingForDisplayInventory, !sessionSuspended {
        reapplyNotBefore = Date()
      }
      return
    }
    // Preserve Show All Temporarily's resume-on-open behavior without closing the popover.
    resumeLayout(fromDropdown: true)
  }

  func setPlacement(_ key: String, _ placement: Placement) {
    guard canEditPlacement(key), let saved = layout.items.first(where: { $0.id == key }),
      saved.placement != placement, canChoosePlacement(for: saved) else { return }
    let item = liveItem(key)
    var next = layout
    next.place(key, in: placement)
    guard replaceLayout(next, undoable: true) else { return }
    if let item { applyPlacementChange(key, from: saved.placement, item: item) }
  }

  private func discardDeferredPlacements() {
    recoveryScheduler.cancel()
    if !deferredPlacements.requests.isEmpty { deferredPlacements = PlacementBacklog() }
  }

  var canRetryIndividualPlacement: Bool {
    !deferredPlacements.paused || (concealed && !native.hasPendingActivation)
  }

  func togglePlacementPause() {
    deferredPlacements.togglePause()
    if deferredPlacements.isWaiting { scheduleRecovery(after: 0.25) }
    else if !waitingForDisplayInventory { recoveryScheduler.cancel() }
  }

  private func resumeDeferredPlacements() {
    guard !native.hasPendingActivation, !dropdownShown,
      NativeMenuBarController.physicalInputIsIdle(recentMovement: true) else {
      scheduleRecovery(after: 0.25)
      return
    }
    // Validate the entire batch before starting a move. A revealed section
    // can require all saved placements, including a different queued item.
    let requests = deferredPlacements.requests
    for (key, request) in requests {
      let destination = layout.items.first { $0.id == key }?.placement
      guard request.matches(liveItem(key), destination: destination),
        let item = liveItem(key), isManageable(item) else {
        discardDeferredPlacements()
        reapplyNotBefore = nil
        message = L("Menu-bar items changed. Review the layout before hiding again.")
        return
      }
    }
    for saved in layout.items {
      if let request = requests[saved.id] {
        retryPlacement(saved.id, priorInterruptions: request.interruptions)
      }
    }
  }

  func retryPlacement(_ key: String, priorInterruptions: Int = 0) {
    guard canEditPlacement(key), let item = liveItem(key), isManageable(item) else { return }
    if visibleMirrorKeys.contains(key), layout.hiddenKeys.contains(key) {
      native.refreshConcealedMirrors()
      refresh(showProgress: false)
      return
    }
    let menuBar = layout.items.filter { $0.placement == .menuBar }
    var visiblePlacement: NativeMenuBarController.VisiblePlacement = .leftmost
    if let index = menuBar.firstIndex(where: { $0.id == key }), index > 0 {
      let next = menuBar.dropFirst(index + 1).compactMap { liveItem($0.id) }
        .first { native.isBehindBoundary($0) == false }
      visiblePlacement = next.map { .before($0) } ?? .beforeLauncher
    }
    enqueuePlacement(key, visiblePlacement: visiblePlacement, priorInterruptions: priorInterruptions)
  }

  private func applyPlacementChange(_ key: String, from previous: Placement, item: ClassifiedSourceItem,
    visiblePlacement: NativeMenuBarController.VisiblePlacement = .leftmost) {
    // Both hidden lanes share one native section; only the proxy list changes.
    if previous != .menuBar, layout.items.first(where: { $0.id == key })?.placement != .menuBar,
      concealed, !native.hasPendingActivation, native.isBehindBoundary(item) == true {
      if layout.items.first(where: { $0.id == key })?.placement == .alwaysHidden {
        proxyImages.removeValue(forKey: key)
      }
      return
    }
    enqueuePlacement(key, visiblePlacement: visiblePlacement)
  }

  private func enqueuePlacement(_ key: String,
    visiblePlacement: NativeMenuBarController.VisiblePlacement = .leftmost, automatic: Bool = false,
    priorInterruptions: Int = 0) {
    guard let source = liveItem(key), let saved = layout.items.first(where: { $0.id == key }) else { return }
    if automatic && deferredPlacements.requests[key] != nil { return }
    // A full Apply would also move every paused row, so save new intent until Resume.
    if deferredPlacements.paused, !native.isConcealed || native.hasPendingActivation {
      deferredPlacements.hold(key, source: source, to: saved.placement)
      return
    }
    if deferredPlacements.requests[key] != nil { deferredPlacements.remove(key) }
    if !placementOperationRunning {
      placementStatuses = Dictionary(uniqueKeysWithValues: layout.items.map { ($0.id, status(for: $0)) })
    }
    pendingPlacements[key] = .init(source: source, destination: saved.placement, interruptions: priorInterruptions)
    pendingVisiblePlacements[key] = visiblePlacement
    if automatic { automaticPlacementKeys.insert(key) }
    else { automaticPlacementKeys.remove(key) }
    guard !placementOperationRunning else { return }
    placementOperationRunning = true
    attemptedLaunchRestore = true
    message = nil
    runOperation(revealOnFailure: false, deactivateApp: false, diagnosticContext: "placement", cleanup: {
      self.placementOperationRunning = false
      self.pendingPlacements.removeAll()
      self.placementStatuses.removeAll()
      self.pendingVisiblePlacements.removeAll()
      self.automaticPlacementKeys.removeAll()
    }) {
      var warnings: [String] = []
      while !self.pendingPlacementKeys.isEmpty {
        try Task.checkCancellation()
        let keys = self.pendingPlacementKeys
        let automatic = self.automaticPlacementKeys
        let requested = self.layout
        let visiblePlacements = self.pendingVisiblePlacements
        do {
          if Self.canApplyPlacementsIndividually(keys: keys, layout: requested,
            concealed: self.native.isConcealed, hasPendingActivation: self.native.hasPendingActivation) {
            var failedSource: ClassifiedSourceItem?
            var deferredWarnings: [String] = []
            let batchWarnings = try await Self.applyIndividualPlacementsWithFallback(
              requested.items.filter { keys.contains($0.id) }, diagnosticHistory: self.diagnosticHistory,
              move: { saved in
              failedSource = nil
              try Task.checkCancellation()
              guard let item = self.liveItem(saved.id), self.isManageable(item) else { return false }
              guard self.pendingPlacements[saved.id]?.matches(item, destination: saved.placement) == true
                else { throw NativeMenuActionError.inventoryUnavailable }
              let toHidden = saved.placement != .menuBar
              if toHidden && self.native.isBehindBoundary(item) == true { return false }
              // A prior interrupted batch may already have moved this source.
              // Only order verification remains for an already visible item.
              if !toHidden, (self.pendingPlacements[saved.id]?.interruptions ?? 0) > 0,
                self.native.placementState(of: item).isVerifiedVisible { return false }
              guard Self.takePlacementAttempt(automatic: automatic.contains(saved.id),
                repair: &self.hiddenSourceRepairs[saved.id], source: item, now: Date()) else { return false }
              failedSource = item
              let moved: ClassifiedSourceItem
              do {
                moved = try await (toHidden
                  ? self.native.hideWhileConcealed(item)
                  : self.native.showWhileConcealed(item, placement: visiblePlacements[saved.id] ?? .leftmost,
                    returningMenuBarItem: automatic.contains(saved.id) || self.offscreenMenuBarKeys.contains(saved.id)))
              } catch is CancellationError { throw CancellationError() }
              catch let error as NativeMenuActionError {
                self.recordOperationFailure(error, context: "placement",
                  affectedBundles: item.observation.bundleIdentifier.map { [$0] } ?? [])
                if automatic.contains(saved.id),
                  Self.deferAutomaticPlacementFailure(error, repair: &self.hiddenSourceRepairs[saved.id]) {
                  deferredWarnings.append(error.localizedDescription)
                  failedSource = nil
                  return false
                }
                throw error
              }
              catch {
                self.recordOperationFailure(error, context: "placement",
                  affectedBundles: item.observation.bundleIdentifier.map { [$0] } ?? [])
                throw AppError.message("\(self.name(for: saved.id)): \(error.localizedDescription)")
              }
              if let index = self.items.firstIndex(where: { $0.identity.persistentKey == saved.id }) {
                self.items[index] = moved
              }
              failedSource = nil
              return true
            }, refresh: {
              try await self.freshOperationInventory(preservingConcealment: true)
              if let original = failedSource {
                guard let key = original.identity.persistentKey, let current = self.liveItem(key),
                  NativeMenuBarController.preservesSourceIdentity(original: original, current: current),
                  original.observation.statusWindowIdentifier == current.observation.statusWindowIdentifier else {
                  self.recordReveal(.identityReview,
                    affectedBundles: original.observation.bundleIdentifier.map { [$0] } ?? [])
                  throw AppError.message(L("Menu-bar items changed. Review the layout before hiding again."))
                }
              }
            }, verifyConcealed: {
              guard self.native.isConcealed, !self.native.hasPendingActivation else {
                throw NativeMenuActionError.inventoryUnavailable
              }
            }, reorder: {
              let explicit = keys.subtracting(automatic)
              if requested.items.contains(where: { explicit.contains($0.id) && $0.placement == .menuBar }) {
                try await self.synchronizeMenuBarOrder(self.menuBarItems(in: requested), allowing: .only(explicit))
              }
            })
            warnings += batchWarnings + deferredWarnings
            self.concealed = self.native.isConcealed
            self.message = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
          } else {
            // A lifecycle repair must never turn into a full Apply if the
            // native state changed between enqueueing and dispatch.
            guard automatic.isEmpty, self.offscreenMenuBarKeys.isDisjoint(with: keys) else {
              throw NativeMenuActionError.inventoryUnavailable
            }
            let restoring = Set(requested.items.filter { keys.contains($0.id) && $0.placement == .menuBar }.map(\.id))
            try await self.applyAndConceal(menuBarMoves: .only(restoring), layout: requested)
          }
        } catch where Self.shouldRetryPlacement(after: error) {
          try Task.checkCancellation()
          self.deferPendingPlacements()
          throw error
        }
        self.automaticPlacementKeys.subtract(keys)
        for key in keys {
          self.pendingPlacements.removeValue(forKey: key)
          self.pendingVisiblePlacements.removeValue(forKey: key)
        }
      }
    }
  }

  func deferPendingPlacements() {
    for (key, request) in pendingPlacements where !automaticPlacementKeys.contains(key) {
      deferredPlacements.deferMove(key, source: request.source, to: request.destination,
        priorInterruptions: request.interruptions)
    }
    pendingPlacements.removeAll()
    if deferredPlacements.isWaiting { scheduleRecovery(after: 0.3) }
  }

  static func canApplyPlacementsIndividually(keys: Set<String>, layout: SavedLayout,
    concealed: Bool, hasPendingActivation: Bool) -> Bool {
    guard concealed, !hasPendingActivation, !keys.isEmpty else { return false }
    return keys.allSatisfy { key in
      layout.items.contains { $0.id == key }
    }
  }

  static func shouldRetryPlacement(after error: Error) -> Bool {
    guard let error = error as? NativeMenuActionError else { return false }
    return [.inputNotIdle, .inputInterrupted, .placementInterrupted].contains(error)
  }

  static func takePlacementAttempt(automatic: Bool, repair: inout HiddenSourceRepair?,
    source: ClassifiedSourceItem, now: Date) -> Bool {
    guard automatic else { return true }
    guard var pending = repair, pending.matches(source), pending.takeAttempt(now: now) else { return false }
    repair = pending
    return true
  }

  static func applyIndividualPlacementsWithFallback(_ placements: [SavedItem],
    diagnosticHistory: DiagnosticHistory = .shared,
    move: (SavedItem) async throws -> Bool, refresh: () async throws -> Void,
    verifyConcealed: () throws -> Void, reorder: () async throws -> Void) async throws -> [String] {
    try verifyConcealed()
    return try await applyPlacementsWithFallback(placements, diagnosticHistory: diagnosticHistory,
      move: move, refresh: refresh,
      repairBoundary: { try verifyConcealed() }, conceal: { try verifyConcealed() }, reorder: reorder)
  }

  static func deferAutomaticPlacementFailure(_ error: Error, repair: inout HiddenSourceRepair?) -> Bool {
    guard let error = error as? NativeMenuActionError,
      [.inputNotIdle, .inputInterrupted, .placementInterrupted, .inventoryUnavailable].contains(error),
      var pending = repair else { return false }
    pending.deferTransientFailure()
    repair = pending
    return true
  }

  func applySavedLayout(menuBarMoves: MenuBarMoves = .savedOrder) {
    runLayoutOperation(recovering: false) { markFailure in
      try await self.applyAndConceal(menuBarMoves: menuBarMoves, markFailure: markFailure)
    }
  }

  func runLayoutOperation(recovering: Bool, fromDropdown: Bool = false,
    operation: @escaping @MainActor ((DiagnosticHistory.SavedLayoutFailure) -> Void) async throws -> Void) {
    guard canApplyLayout else { return }
    discardDeferredPlacements()
    let shouldRecover = recovering || launchRestoreRunning
    attemptedLaunchRestore = true
    message = L("Applying placements…")
    applyingFullLayout = true
    recoveringLayout = shouldRecover
    var failure: DiagnosticHistory.SavedLayoutFailure?
    runOperation(revealOnFailure: false, deactivateApp: !fromDropdown, keepDropdown: fromDropdown,
      diagnosticContext: "layout", savedLayoutFailure: { failure }, cleanup: {
      self.applyingFullLayout = false
      self.recoveringLayout = false
    }) {
      do { try await operation { failure = $0 } }
      catch {
        self.retryLayoutRecovery(after: error, recovering: shouldRecover)
        throw error
      }
    }
  }

  private func retryLayoutRecovery(after error: Error, recovering: Bool) {
    guard recovering, !Task.isCancelled, permissionGranted, !recoveryRequired,
      let error = error as? NativeMenuActionError,
      [.inputNotIdle, .inputInterrupted, .placementInterrupted, .inventoryUnavailable].contains(error) else { return }
    reapplyNotBefore = Date().addingTimeInterval(error == .inventoryUnavailable ? 3 : 0.4)
    modelLog.notice("temporary layout failure; retrying after input and inventory settle: \(error.localizedDescription, privacy: .public)")
  }

  private func freshOperationInventory(preservingConcealment: Bool = false) async throws {
    let result = await inventoryService.operationScan()
    try Task.checkCancellation()
    guard let snapshot = result else { throw NativeMenuActionError.inventoryUnavailable }
    if preservingConcealment {
      let granted = currentAccessibilityPermission() && snapshot.permission == .granted
      if permissionGranted != granted { permissionGranted = granted }
      guard granted, snapshot.layoutReadiness != .unavailable,
        Date().timeIntervalSince(snapshot.capturedAt) <= 3 else {
        scanComplete = false
        throw NativeMenuActionError.inventoryUnavailable
      }
    }
    accept(snapshot)
    try Task.checkCancellation() // identity review or a failed save cancels recovery
    guard permissionGranted, !recoveryRequired else {
      throw AppError.message(message ?? L("A complete, fresh menu-bar inventory is unavailable. Refresh and try again."))
    }
    guard layoutReadiness != .unavailable, Date().timeIntervalSince(snapshot.capturedAt) <= 3 else {
      throw NativeMenuActionError.inventoryUnavailable
    }
  }

  /// A scan can append newly discovered sources to the saved Menu Bar lane.
  /// Resuming concealment must not treat that order as a request to drag them.
  struct LayoutMovePlan {
    let placements: [SavedItem]
    let keepingVisible: Set<String>
    let fixedVisible: Set<String>
    let restoringClipped: Set<String>
    let reorder: Bool

    init(_ layout: SavedLayout, menuBarMoves: MenuBarMoves, savedMenuBarKeys: Set<String> = []) {
      let visible = layout.items.filter { $0.placement == .menuBar }
      let movable = visible.filter { menuBarMoves.allows($0.id) }
      placements = layout.items.filter { $0.placement != .menuBar } + movable
      keepingVisible = Set(visible.map(\.id))
      fixedVisible = keepingVisible.subtracting(movable.map(\.id))
      restoringClipped = layout.hiddenKeys.isEmpty ? []
        : keepingVisible.intersection(savedMenuBarKeys).union(movable.map(\.id))
      reorder = !movable.isEmpty
    }
  }

  private func applyAndConceal(menuBarMoves: MenuBarMoves, layout requested: SavedLayout? = nil,
    markFailure: (DiagnosticHistory.SavedLayoutFailure) -> Void = { _ in }) async throws {
    applyingFullLayout = true
    defer { applyingFullLayout = false }
    let layout = requested ?? self.layout
    reapplyNotBefore = nil
    let plan = LayoutMovePlan(layout, menuBarMoves: menuBarMoves, savedMenuBarKeys: savedMenuBarKeys)
    try await native.prepareLayout(keepingVisible: plan.keepingVisible, fixedVisible: plan.fixedVisible,
      hiddenKeys: layout.hiddenKeys, inventoryRefused: markFailure)
    markFailure(.init(.operationInventory))
    try await freshOperationInventory()
    if case .only = menuBarMoves {
      for saved in plan.placements where saved.placement == .menuBar {
        let key = saved.id
        guard let item = liveItem(key),
          native.clippingPreventsPlacement(item, restoringClipped: plan.restoringClipped) else { continue }
        throw AppError.message("\(name(for: key)): \(L("macOS has clipped this item. Free some menu-bar space, then retry moving it to Menu Bar."))")
      }
    }
    var failedSource: ClassifiedSourceItem?
    let warnings = try await Self.applyPlacementsWithFallback(plan.placements, diagnosticHistory: diagnosticHistory,
      move: { saved in
        failedSource = nil
        guard let item = self.liveItem(saved.id), self.isManageable(item) else { return false }
        let hidden = saved.placement != .menuBar
        let inspection = self.native.placementState(of: item)
        let behind = inspection.behindBoundary
        let clipped = inspection.isClipped
        modelLog.notice("apply \(saved.id, privacy: .public) toHidden=\(hidden) behind=\(String(describing: behind), privacy: .public) clipped=\(clipped)")
        // Only final concealment can safely rebind a clipped Menu Bar source.
        if clipped { return false }
        if hidden ? behind == true : behind != true { return false }
        markFailure(.init(.sourcePlacement))
        do { try await self.native.move(item, toHidden: hidden) }
        catch is CancellationError { throw CancellationError() }
        catch let error as NativeMenuActionError {
          self.recordOperationFailure(error, context: "placement",
            affectedBundles: item.observation.bundleIdentifier.map { [$0] } ?? [])
          throw error
        }
        catch {
          self.recordOperationFailure(error, context: "placement",
            affectedBundles: item.observation.bundleIdentifier.map { [$0] } ?? [])
          failedSource = item
          throw AppError.message("\(self.name(for: saved.id)): \(error.localizedDescription)")
        }
        return true
    }, refresh: {
      markFailure(.init(.operationInventory))
      try await self.freshOperationInventory()
      if let original = failedSource, let key = original.identity.persistentKey {
        let identityChanged: Bool
        if let current = self.liveItem(key) {
          identityChanged = !NativeMenuBarController.preservesSourceIdentity(original: original, current: current)
        } else {
          guard let window = original.observation.statusWindowIdentifier,
            let windows = self.lastCompleteStatusWindows else { throw NativeMenuActionError.inventoryUnavailable }
          identityChanged = windows.contains {
            $0.windowIdentifier == window && $0.processIdentifier == original.observation.processIdentifier
          }
        }
        if identityChanged {
          self.recordReveal(.identityReview,
            affectedBundles: original.observation.bundleIdentifier.map { [$0] } ?? [])
          throw AppError.message(L("Menu-bar items changed. Review the layout before hiding again."))
        }
      }
    }, repairBoundary: {
      try await self.native.prepareLayout(keepingVisible: plan.keepingVisible, fixedVisible: plan.fixedVisible,
        hiddenKeys: layout.hiddenKeys, inventoryRefused: markFailure)
    }, conceal: {
      markFailure(.init(.finalConcealment))
      let hidden = layout.hiddenKeys
      if hidden.isEmpty {
        self.native.reveal()
      } else {
        let result = try await self.native.conceal(allowedKeys: hidden,
          restoringClipped: plan.restoringClipped,
          readSourceStatusWindows: self.inventoryService.readSources)
        self.lastCompleteStatusWindows = result.baseline
        self.updateVisibleMirrors(result.visibleMirrors)
      }
      self.concealed = self.native.isConcealed
    }, reorder: {
      if self.scanComplete && plan.reorder {
        try await self.synchronizeMenuBarOrder(self.menuBarItems(in: layout), allowing: menuBarMoves)
      }
    })
    concealed = native.isConcealed
    message = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
  }

  static func applyPlacementsWithFallback(_ placements: [SavedItem],
    diagnosticHistory: DiagnosticHistory = .shared,
    move: (SavedItem) async throws -> Bool,
    refresh: () async throws -> Void,
    repairBoundary: () async throws -> Void,
    conceal: () async throws -> Void,
    reorder: () async throws -> Void) async throws -> [String] {
    var warnings: [String] = []
    var failedKeys = Set<String>()
    var next = 0
    while next < placements.count {
      try Task.checkCancellation()
      let saved = placements[next]
      next += 1
      guard !failedKeys.contains(saved.id) else { continue }
      let moved: Bool
      do { moved = try await move(saved) }
      catch is CancellationError { throw CancellationError() }
      catch let error as NativeMenuActionError { throw error }
      catch {
        // A refused source must not undo other placements, but its failed move may remove our boundary.
        try Task.checkCancellation()
        try await refresh()
        try await repairBoundary()
        try await refresh()
        warnings.append(error.localizedDescription)
        failedKeys.insert(saved.id)
        // A repaired divider can expose earlier placements; each refused source causes at most one restart.
        next = 0
        continue
      }
      if moved { try await refresh() }
    }
    try Task.checkCancellation()
    try await conceal()
    try Task.checkCancellation()
    do { try await reorder() }
    catch is CancellationError { throw CancellationError() }
    catch {
      diagnosticHistory.record(.layout,
        outcome: NativeMenuBarController.shouldRetrySelectedReturn(after: error) ? .deferred : .failed,
        reason: NativeMenuBarController.diagnosticReason(error), operation: .menuBarOrder)
      warnings.append(error.localizedDescription)
    }
    return warnings
  }

  static func deliverActivationOnce(
    activate: @MainActor (_ deliveryStarted: @MainActor () -> Void) async throws -> Void,
    cleanupUndelivered: () -> Void) async throws {
    try Task.checkCancellation()
    var deliveryStarted = false
    do { try await activate { deliveryStarted = true } }
    catch {
      // Inventory can become stale after a pointer button event was posted.
      if !deliveryStarted, !Task.isCancelled, let failure = error as? NativeMenuActionError,
        [.inputNotIdle, .inventoryUnavailable].contains(failure) {
        cleanupUndelivered()
      }
      throw error
    }
  }

  func prepareActivation(_ item: ClassifiedSourceItem,
    prepare: (ClassifiedSourceItem, @MainActor (InventorySnapshot) throws -> Void) async throws -> ClassifiedSourceItem,
    revalidate: @escaping @MainActor (InventorySnapshot) -> Void) async throws -> ClassifiedSourceItem {
    // Deactivating the dropdown can move the AX row to another connected display.
    // Only the first pre-promotion scan may follow it. Screen notifications,
    // explicit Reveal and session changes still cancel the operation.
    func verify(_ snapshot: InventorySnapshot) throws {
      try Task.checkCancellation()
      guard currentAccessibilityPermission(), snapshot.layoutReadiness != .unavailable
      else { throw NativeMenuActionError.inventoryUnavailable }
      let wasConcealed = concealed
      revalidate(snapshot)
      try Task.checkCancellation()
      guard concealed == wasConcealed, layoutAvailable, unsafeScans == 0,
        let key = item.identity.persistentKey, let current = liveItem(key),
        isManageable(current), NativeMenuBarController.preservesSourceIdentity(original: item, current: current)
      else { throw NativeMenuActionError.inventoryUnavailable }
      message = nil
    }

    let revision = displayChangeRevision
    do {
      canFollowActiveRow = true
      defer { canFollowActiveRow = false }
      return try await prepare(item) { snapshot in
        if !self.layoutAvailable { try verify(snapshot) }
      }
    } catch NativeMenuActionError.inventoryUnavailable {
      try Task.checkCancellation()
      guard displayChangeRevision != revision, waitingForDisplayInventory,
        !native.hasPendingActivation else { throw NativeMenuActionError.inventoryUnavailable }
    }

    operationDisplayRevision = displayChangeRevision
    // Use the new preparation's bracketed scan. A separate AX pass would wait
    // for every owner again and could describe a different row.
    return try await prepare(item) { snapshot in
      guard self.concealed else { throw NativeMenuActionError.inventoryUnavailable }
      try verify(snapshot)
      modelLog.notice("verified new active menu-bar row before promotion")
    }
  }

  func activate(_ item: ClassifiedSourceItem, secondary: Bool = false) {
    guard canActivate(item) else { return }
    let owner = NSRunningApplication(processIdentifier: item.observation.processIdentifier)
    // A previous panel's lifetime must never restore this new interaction.
    cancelPanelWatch()
    activeProxyKey = item.identity.persistentKey
    var refusal = DiagnosticHistory.ActivationRefusal.previousReturn
    runOperation(restoreSettingsFocus: false, revealOnFailure: false, showSettingsOnFailure: true,
      diagnosticContext: "activation", affectedBundles: item.observation.bundleIdentifier.map { [$0] } ?? [],
      activationRefusal: { refusal }, cleanup: { if !self.observingMenu { self.activeProxyKey = nil } }) {
      self.message = nil
      if self.native.hasPendingActivation { try await self.returnPromotedItem() }
      refusal = .readiness
      try await self.native.waitForActivationReadiness(item, secondary: secondary)
      refusal = .preparation
      let prepared: ClassifiedSourceItem
      do {
        prepared = try await self.prepareActivation(item, prepare: self.native.prepareActivation,
          revalidate: self.accept)
      } catch {
        // No activation was delivered, so a partially promoted source can return safely.
        self.watchPanel(dismissed: true)
        throw error
      }
      let pid = item.observation.processIdentifier
      let interaction = await NativeMenuInteraction(processIdentifier: pid)
      var backgroundObservation = false
      defer { if !backgroundObservation { interaction?.cancel() } }
      var responseTimedOut = false
      var cleanupScheduled = false
      refusal = .delivery
      do {
        try await Self.deliverActivationOnce(activate: { deliveryStarted in
          try await self.native.activatePrepared(prepared, secondary: secondary, deliveryStarted: deliveryStarted)
        }, cleanupUndelivered: {
          cleanupScheduled = self.watchPanel(dismissed: true)
        })
      }
      catch NativeMenuActionError.responseTimedOut { responseTimedOut = true }
      catch {
        if !cleanupScheduled {
          backgroundObservation = self.watchPanel(interaction: interaction, owner: owner)
        }
        throw error
      }
      refusal = .response
      self.observingMenu = true
      let dismissed = await interaction?.waitForDismissal(retainingObservationOnTimeout: true) == true
      self.observingMenu = false
      try Task.checkCancellation()
      if responseTimedOut && !dismissed && interaction?.observedInterface != true {
        backgroundObservation = self.watchPanel(interaction: interaction, owner: owner)
        throw NativeMenuActionError.responseTimedOut
      }
      if dismissed {
        refusal = .selectedReturn
        try await self.returnPromotedItem(automatically: true)
      } else {
        backgroundObservation = self.watchPanel(interaction: interaction, owner: owner)
        if backgroundObservation && !self.observingMenu {
          self.message = L("This app stays visible while its panel is in use. Open TrayNook again to return it to the hidden section.")
        }
      }
    }
  }

  /// Once the panel the activation opened is gone, return the item on its own
  /// so the next click on the tray icon opens the dropdown directly.
  private func returnPromotedItem(automatically: Bool = false) async throws {
    // Let the user finish the gesture that dismissed the menu. The existing
    // panel watcher can wait without holding the dropdown busy.
    if waitingForDisplayInventory || (automatically && (dropdownShown || !NativeMenuBarController.returnPointerIsQuiet())) {
      watchPanel(dismissed: true)
      return
    }
    do { try await native.restoreActivation() }
    catch {
      if NativeMenuBarController.shouldRetrySelectedReturn(after: error) {
        watchPanel(dismissed: true)
      }
      throw error
    }
  }

  @discardableResult private func watchPanel(interaction: NativeMenuInteraction? = nil,
    owner: NSRunningApplication? = nil, dismissed: Bool = false) -> Bool {
    guard !Task.isCancelled else { return false }
    cancelPanelWatch()
    guard native.hasPendingActivation,
      dismissed || interaction?.observedInterface == true || owner != nil else { return false }
    observingMenu = !dismissed && interaction?.observedInterface == true
    let isPending = { [weak self] in self?.native.hasPendingActivation == true }
    panelWatch = Task { [weak self] in
      defer {
        interaction?.cancel()
        // A cancelled watcher may already have a successor.
        if !Task.isCancelled {
          self?.panelWatch = nil
          self?.setMenuObserved(false)
        }
      }
      let ready = await MenuHandoff.waitForReturn(dismissed: dismissed, isPending: isPending, sample: {
        if owner?.isTerminated == true { return .dismissed }
        guard let interaction else { return .unknown }
        if await interaction.dismissalObserved() { return .dismissed }
        return interaction.observedInterface ? .open : .unknown
      }, observing: { [weak self] in self?.setMenuObserved($0) }, ready: { [weak self] in
        self?.canReturnPromotedItem == true
      })
      guard ready, !Task.isCancelled else { return }
      do {
        try await NativeMenuBarController.retrySelectedReturn(isPending: isPending) { [weak self] in
          guard let self, !Task.isCancelled else { throw CancellationError() }
          try await self.restoreAfterDismissal()
        }
      } catch {
        // The operation reports permanent errors. The next explicit action can retry.
      }
    }
    return true
  }

  private func setMenuObserved(_ observed: Bool) {
    guard observingMenu != observed else { return }
    observingMenu = observed
    if !observed {
      activeProxyKey = nil
      message = nil
      if waitingForDisplayInventory { refresh(showProgress: false) }
    }
  }

  private var canReturnPromotedItem: Bool {
    !busy && !dropdownShown && !waitingForDisplayInventory && !sessionSuspended
      && NativeMenuBarController.returnPointerIsQuiet()
  }

  private func restoreAfterDismissal() async throws {
    guard canReturnPromotedItem else { throw NativeMenuActionError.inputNotIdle }
    modelLog.notice("interface closed; returning the promoted item")
    var outcome: Result<Void, Error>?
    runOperation(restoreSettingsFocus: false, revealOnFailure: false, deactivateApp: false,
      diagnosticContext: "selectedReturn") {
      do {
        try await self.native.restoreActivation()
        self.message = nil
        outcome = .success(())
      } catch {
        outcome = .failure(error)
        throw error
      }
    }
    guard let task = operationTask else { throw NativeMenuActionError.inputNotIdle }
    await task.value
    try Task.checkCancellation()
    guard let outcome else { throw CancellationError() }
    try outcome.get()
  }

  private func cancelPanelWatch() {
    panelWatch?.cancel()
    panelWatch = nil
    if observingMenu {
      observingMenu = false
      activeProxyKey = nil
    }
  }

  func runOperation(restoreSettingsFocus: Bool = true, revealOnFailure: Bool = true, deactivateApp: Bool = true,
    keepDropdown: Bool = false, showSettingsOnFailure: Bool = false,
    diagnosticContext: String = "operation", affectedBundles: [String] = [],
    savedLayoutFailure: (@MainActor () -> DiagnosticHistory.SavedLayoutFailure?)? = nil,
    activationRefusal: (@MainActor () -> DiagnosticHistory.ActivationRefusal)? = nil,
    cleanup: (@MainActor () -> Void)? = nil,
    _ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy, !sessionSuspended else { cleanup?(); return }
    let previousReveal = lastReveal
    let diagnosticCategory: DiagnosticHistory.Category? = switch diagnosticContext {
    case "layout", "placement", "menuBarOrder": .layout
    case "activation": .activation
    default: nil
    }
    let diagnosticOperation: DiagnosticHistory.Operation? = switch diagnosticContext {
    case "layout": .savedLayout
    case "placement": .placement
    case "menuBarOrder": .menuBarOrder
    case "activation": .activation
    default: nil
    }
    let diagnosticID = UUID()
    if let diagnosticCategory {
      diagnosticHistory.record(diagnosticCategory, outcome: .started,
        operation: diagnosticOperation, bundleIdentifier: affectedBundles.first, operationID: diagnosticID)
    }
    operationDisplayRevision = displayChangeRevision
    operationInitialReveal = previousReveal
    let affected = affectedBundles + (native.pendingActivationBundleIdentifier.map { [$0] } ?? [])
    busy = true
    cancelScan()
    if !keepDropdown { closeDropdown?() }
    let wasActive = NSApp.isActive
    if deactivateApp { NSApp.deactivate() }
    operationTask = Task {
      var failed = false
      var diagnosticOutcome = DiagnosticHistory.Outcome.completed
      var diagnosticReason: DiagnosticHistory.Reason?
      do {
        try Task.checkCancellation()
        try await operation()
      }
      catch is CancellationError {
        diagnosticOutcome = .cancelled
        if revealOnFailure, operationDisplayRevision == displayChangeRevision { native.reveal() }
      }
      catch NativeMenuActionError.inputNotIdle {
        diagnosticOutcome = .deferred
        diagnosticReason = .inputNotIdle
        if operationDisplayRevision == displayChangeRevision {
          failed = true
          if lastReveal == previousReveal {
            recordOperationFailure(NativeMenuActionError.inputNotIdle, context: diagnosticContext, affectedBundles: affected)
          }
          message = diagnosticContext == "placement" && !deferredPlacements.requests.isEmpty
            ? nil : NativeMenuActionError.inputNotIdle.localizedDescription
        }
      }
      catch {
        diagnosticOutcome = NativeMenuBarController.shouldRetrySelectedReturn(after: error) ? .deferred : .failed
        diagnosticReason = NativeMenuBarController.diagnosticReason(error)
        if operationDisplayRevision == displayChangeRevision {
          failed = true
          if lastReveal == previousReveal {
            recordOperationFailure(error, context: diagnosticContext, affectedBundles: affected)
          }
          preservingRevealReason {
            if revealOnFailure { native.reveal() }
            message = diagnosticContext == "placement" && !deferredPlacements.requests.isEmpty
              && Self.shouldRetryPlacement(after: error) ? nil : error.localizedDescription
            if diagnosticOutcome == .deferred {
              modelLog.notice("operation deferred: \(diagnosticReason?.rawValue ?? "unknown", privacy: .public)")
            } else {
              modelLog.error("operation failed: \(error.localizedDescription, privacy: .public)")
            }
            if launchRestoreRunning && reapplyNotBefore == nil { modelLog.notice("settings: launch restore failed"); showSettings?() }
          }
        }
      }
      if let diagnosticCategory {
        let failure = diagnosticReason == .inventoryUnavailable ? savedLayoutFailure?() : nil
        let refusal = diagnosticOutcome == .failed || diagnosticOutcome == .deferred
          ? activationRefusal?() : nil
        diagnosticHistory.record(diagnosticCategory, outcome: diagnosticOutcome, reason: diagnosticReason,
          operation: diagnosticOperation, bundleIdentifier: affectedBundles.first, operationID: diagnosticID,
          savedLayoutRefusal: failure?.stage, controlGeometryRefusal: failure?.controlGeometry,
          activationRefusal: refusal)
      }
      cleanup?()
      launchRestoreRunning = false
      concealed = native.isConcealed
      busy = false
      operationInitialReveal = nil
      operationTask = nil
      applyPendingMenuBarOrder()
      if deactivateApp && restoreSettingsFocus && wasActive { NSApp.activate(ignoringOtherApps: true) }
      if diagnosticContext != "placement" || !deferredPlacements.isWaiting { refresh() }
      if failed && showSettingsOnFailure && !Task.isCancelled {
        preservingRevealReason { showSettings?() }
      }
    }
  }

  func restoreAll() {
    guard !busy, !recoveryRequired else { return }
    reveal()
    var next = layout; next.restoreAll()
    if replaceLayout(next, undoable: true, restoringAll: true) { applyRestoredMenuBarOrder() }
  }

  private func applyRestoredMenuBarOrder(limitedTo keys: Set<String>? = nil) {
    let ordered = menuBarItems(in: layout, limitedTo: keys)
    if ordered.count > 1 {
      pendingMenuBarOrder = ordered
      applyPendingMenuBarOrder()
    }
    message = L("All items are revealed. Saved placements are now Menu Bar.")
  }

  /// Reorder one lane's keys, keeping the rest of the layout in place.
  func setOrder(_ keys: [String], undoable: Bool) {
    guard canEdit, let next = layout.reordering(keys) else { return }
    replaceLayout(next, undoable: undoable, applyingMenuBarOrder: true)
  }

  var previewLayout: SavedLayout {
    guard !busy, let order = menuBarPreviewOrder else { return layout }
    let menuBarKeys = Set(layout.items.lazy.filter { $0.placement == .menuBar }.map(\.id))
    return layout.reordering(order.keys.filter { menuBarKeys.contains($0) }) ?? layout
  }

  private func menuBarItems(in layout: SavedLayout, limitedTo keys: Set<String>? = nil) -> [ClassifiedSourceItem] {
    layout.items.filter { $0.placement == .menuBar && keys?.contains($0.id) != false }
      .compactMap { liveItem($0.id) }.filter { isManageable($0) }
  }

  private func applyPendingMenuBarOrder() {
    guard !busy, let ordered = pendingMenuBarOrder else { return }
    pendingMenuBarOrder = nil
    guard canEdit else { return }
    attemptedLaunchRestore = true
    message = nil
    runOperation(revealOnFailure: false, deactivateApp: false, diagnosticContext: "menuBarOrder") {
      if self.native.hasPendingActivation { try await self.native.restoreActivation() }
      try await self.synchronizeMenuBarOrder(ordered)
    }
  }

  private func synchronizeMenuBarOrder(_ ordered: [ClassifiedSourceItem],
    allowing moves: MenuBarMoves = .savedOrder) async throws {
    guard ordered.count > 1 else { return }
    do {
      if let applyMenuBarOrder { try await applyMenuBarOrder(ordered) }
      else { try await native.reorderMenuBarItems(ordered, allowing: moves) }
    } catch is CancellationError { throw CancellationError() }
    catch {
      recordOperationFailure(error, context: "menuBarOrder",
        affectedBundles: ordered.compactMap { $0.observation.bundleIdentifier })
      throw error
    }
  }

  /// Mouse movement edits a local preview; persist one final drop and one Undo.
  @discardableResult func commitPreviewMove(_ key: String, to placement: Placement, before anchor: String? = nil,
    usingDisplayedOrder: Bool = false) -> Bool {
    guard canEdit, let source = liveItem(key), isManageable(source),
      let previousPlacement = layout.items.first(where: { $0.id == key })?.placement else { return false }
    if let anchor {
      guard let destination = liveItem(anchor),
        layout.items.contains(where: { $0.id == anchor && $0.placement == placement }),
        placement == .menuBar || isManageable(destination) else { return false }
    }
    let baseline = usingDisplayedOrder && (previousPlacement == .menuBar || placement == .menuBar)
      ? previewLayout : layout
    guard let next = baseline.moving(key, to: placement, before: anchor) else { return false }
    guard next != layout else { return true }
    guard replaceLayout(next, undoable: true,
      applyingMenuBarOrder: previousPlacement == placement && placement == .menuBar) else { return false }
    if previousPlacement != placement {
      let visiblePlacement: NativeMenuBarController.VisiblePlacement = anchor.flatMap { liveItem($0) }
        .map { .before($0) } ?? .beforeLauncher
      applyPlacementChange(key, from: previousPlacement, item: source, visiblePlacement: visiblePlacement)
    }
    return true
  }

  func canForget(_ key: String) -> Bool {
    canEdit && liveItem(key) == nil
  }

  func forget(_ key: String) {
    guard canForget(key) else { return }
    var next = layout; next.items.removeAll { $0.id == key }
    replaceLayout(next, undoable: true)
  }

  func setRowCapacity(_ count: Int) {
    guard !recoveryRequired else { return }
    layout.rowCapacity = min(30, max(1, count)); persist()
  }

  func resetLayout() {
    guard !busy else { return }
    reveal()
    do {
      let reset = SavedLayout(rowCapacity: layout.rowCapacity)
      try store?.save(reset)
      layout = reset; recoveryRequired = false
      savedMenuBarKeys.removeAll()
      undoManager.removeAllActions(); message = nil; refresh()
    } catch { message = L("Could not save layout. Check available disk space and folder permissions.") }
  }

  @discardableResult private func replaceLayout(_ next: SavedLayout, undoable: Bool,
    applyingMenuBarOrder: Bool = false, restoringAll: Bool = false, originalKeys: Set<String>? = nil) -> Bool {
    let previous = layout
    guard previous != next else { return true }
    for (key, request) in deferredPlacements.requests
      where next.items.first(where: { $0.id == key })?.placement != request.destination {
      deferredPlacements.remove(key)
    }
    for key in previous.hiddenKeys.symmetricDifference(next.hiddenKeys) {
      hiddenSourceRepairs.removeValue(forKey: key)
      offscreenMenuBarKeys.remove(key)
      if visibleMirrorKeys.contains(key) { visibleMirrors = visibleMirrors.filter { $0.bundle != key } }
    }
    layout = next
    guard persist() else { return false }
    savedMenuBarKeys.formUnion(previous.hiddenKeys)
    savedMenuBarKeys.formIntersection(next.items.filter { $0.placement == .menuBar }.map(\.id))
    if undoable {
      // Keep the original scope through successive Undo/Redo registrations.
      let orderKeys = originalKeys ?? Set(items.filter { isManageable($0) }.compactMap(\.identity.persistentKey))
      undoManager.registerUndo(withTarget: self) { target in
        MainActor.assumeIsolated {
          let restored = target.layout.undoingChange(from: previous, to: next)
          // Changing the proxy order or an offline app never needs to reveal other apps.
          let changed = target.layout.hiddenKeys.symmetricDifference(restored.hiddenKeys)
            .filter { target.liveItem($0) != nil }
          let merge = restoringAll && restored.hiddenKeys.isEmpty
          if merge || (!changed.isEmpty && target.busy) { target.reveal() }
          guard target.replaceLayout(restored, undoable: true, applyingMenuBarOrder: applyingMenuBarOrder,
            restoringAll: restoringAll, originalKeys: orderKeys), !applyingMenuBarOrder else { return }
          if merge {
            target.applyRestoredMenuBarOrder(limitedTo: orderKeys)
          } else if !changed.isEmpty {
            if target.canEdit {
              if changed.count == 1, let key = changed.first, target.concealed {
                target.retryPlacement(key)
              } else {
                target.applySavedLayout(menuBarMoves: .only(changed))
              }
            } else {
              target.message = L("Previous layout saved. Choose Apply Saved Layout when editing resumes.")
            }
          }
        }
      }
      undoManager.setActionName(L("Change Layout"))
    }
    if applyingMenuBarOrder {
      let ordered = menuBarItems(in: next, limitedTo: originalKeys)
      let prior = menuBarItems(in: previous, limitedTo: originalKeys)
      if ordered.count > 1,
        ordered.compactMap(\.identity.persistentKey) != prior.compactMap(\.identity.persistentKey) {
        pendingMenuBarOrder = ordered
        applyPendingMenuBarOrder()
      }
    }
    return true
  }

  @discardableResult private func persist() -> Bool {
    guard !recoveryRequired else { return false }
    do { try store?.save(layout); return true }
    catch {
      reveal(cause: .operationFailure)
      recordReveal(.operationFailure, failure: "layoutSaveFailed")
      recoveryRequired = true
      message = L("Could not save layout. Check available disk space and folder permissions.")
      return false
    }
  }

  func requestAccessibility() {
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    openAccessibilitySettings()
  }

  func openAccessibilitySettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
  }

  func setLoginEnabled(_ enabled: Bool) {
    do {
      let status = try loginItemStatus.setEnabled(enabled)
      loginEnabled = loginItemStatus.isEnabled
      if status == .requiresApproval {
        message = L("Approve TrayNook in System Settings → General → Login Items.")
      }
    } catch {
      loginEnabled = loginItemStatus.isEnabled
      message = L("Could not change Launch at Login. Check System Settings → General → Login Items.")
    }
  }

  func refreshLoginStatus() {
    _ = loginItemStatus.refresh()
    if loginEnabled != loginItemStatus.isEnabled { loginEnabled = loginItemStatus.isEnabled }
  }

  private func observeApplicationChanges() {
    guard runningApplicationsObservation == nil else { return }
    let workspace = NSWorkspace.shared
    // Launch and termination notifications omit accessory apps.
    runningApplicationsObservation = workspace.observe(\.runningApplications, options: [.old, .new]) { [weak self] _, change in
      let changed = Set(change.oldValue ?? []).symmetricDifference(Set(change.newValue ?? []))
      let bundles = changed.compactMap(\.bundleIdentifier)
      let affected = !changed.isEmpty && bundles.count == changed.count ? Set(bundles) : nil
      Task { @MainActor [weak self] in
        guard let self, self.runningApplicationsObservation != nil else { return }
        self.runningApplicationsChanged(bundles: affected)
      }
    }
    let center = workspace.notificationCenter
    for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
      NSWorkspace.didRenameVolumeNotification] {
      applicationObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.invalidateApplicationIcons() }
      })
    }
  }

  func runningApplicationsChanged(bundles: Set<String>? = nil) {
    observationRevision &+= 1
    if let bundles {
      for bundle in bundles { applicationIcons.invalidate(bundle: bundle) }
      objectWillChange.send()
    } else {
      invalidateApplicationIcons()
    }
    refreshInventory(showProgress: false, followUpIfRunning: true)
  }

  func diagnosticsReport() -> DiagnosticsReport {
    let info = Bundle.main.infoDictionary ?? [:]
    return DiagnosticsReport(version: info["CFBundleShortVersionString"] as? String ?? "development",
      build: info["CFBundleVersion"] as? String ?? "0",
      macOS: ProcessInfo.processInfo.operatingSystemVersionString,
      permissionGranted: permissionGranted, scanComplete: scanComplete, sessionSuspended: sessionSuspended,
      recoveryRequired: recoveryRequired,
      concealed: concealed, screenRecordingGranted: screenRecordingGranted,
      proxyGlyphsEnabled: ProxyImageCapture.prefersGlyphs, lastReveal: lastReveal,
      reapplyNotBefore: reapplyNotBefore, recoveringLayout: recoveringLayout, busy: busy, scanning: scanning,
      nativeBusy: native.isBusy, incompleteScans: incompleteScans, unsafeScans: unsafeScans,
      hasPendingActivation: native.hasPendingActivation,
      pendingActivationBundle: native.pendingActivationBundleIdentifier,
      panelWatch: panelWatch != nil, dropdownShown: dropdownShown,
      diagnosticHistoryEnabled: diagnosticHistory.url != nil,
      pendingPlacementCount: pendingPlacementKeys.count + deferredPlacements.requests.count,
      automaticPlacementCount: automaticPlacementKeys.count,
      pendingPlacementBundles: pendingPlacementKeys.union(deferredPlacements.requests.keys).map(Self.bundle(ofKey:)),
      automaticPlacementBundles: automaticPlacementKeys.map(Self.bundle(ofKey:)),
      hiddenSourceRepairs: hiddenSourceRepairs.values.map {
        DiagnosticsReport.Repair(bundleIdentifier: $0.source.observation.bundleIdentifier,
          attempts: $0.attempts, notBefore: $0.notBefore)
      })
  }

  func copyDiagnostics() {
    let summary = diagnosticsReport().text
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(summary, forType: .string)
    message = L("Diagnostics copied. Includes affected-app bundle identifiers; no full app inventory, item labels, window titles, or images.")
  }

  static func verifyRankedDisplayRecovery(native: NativeMenuBarController) -> Bool {
    let onReveal = native.onReveal
    let onExternalReveal = native.onExternalReveal
    let onMenuBarRowChange = native.onMenuBarRowChange
    defer {
      native.onReveal = onReveal
      native.onExternalReveal = onExternalReveal
      native.onMenuBarRowChange = onMenuBarRowChange
    }
    func siblings(windowOffset: UInt32) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify([0, 1].map { index in
        RawSourceItemObservation(runtimeID: "10:\(index)", processIdentifier: 10,
          bundleIdentifier: "example.pair", applicationName: "Fixture", role: "AXMenuBarItem",
          frame: ItemFrame(x: 1100 + Double(index) * 24, y: 0, width: 24, height: 24),
          actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
          isOnscreen: true, statusWindowIdentifier: windowOffset + UInt32(index))
      })
    }
    for (displayPending, unsafe) in [(true, false), (false, false), (true, true)] {
      let model = AppModel(native: native, store: nil)
      let original = siblings(windowOffset: 1)
      let mirrored = siblings(windowOffset: 11)
      model.layout.items = [SavedItem(id: "example.pair#w0", placement: .dropdown),
        SavedItem(id: "example.pair#w1", placement: .menuBar)]
      let saved = model.layout
      model.items = original
      model.previousItems = original
      model.permissionGranted = true
      model.scanComplete = true
      model.concealed = true
      if displayPending { model.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue) }
      let prepared = PreparedInventory(observed: mirrored, statusWindows: [],
        changes: keyedChanges(from: original, to: mirrored), known: Set(saved.items.map(\.id)),
        hidden: ["example.pair#w0"])
      let inspection = NativeMenuBarController.Inspection(setupMessage: nil, items: [
        "10:0": .init(behindBoundary: true, isClipped: false, isVerifiedVisible: false),
        "10:1": .init(behindBoundary: unsafe, isClipped: false, isVerifiedVisible: !unsafe),
      ])
      model.applyInventory(prepared, inspection: inspection)
      if displayPending && !unsafe {
        guard model.concealed, !model.canEdit, !model.canEditPlacement("example.pair#w0"),
          model.items == original, model.previousItems == original, model.layout == saved,
          model.lastCompleteStatusWindows == nil, model.reapplyNotBefore == nil, model.lastReveal == nil else {
          fputs("TRAYNOOK_DISPLAY_MIRRORS_CHANGED_RANKED_IDENTITIES\n", stderr)
          return false
        }
        model.reveal()
        guard !model.waitingForDisplayInventory, model.lastReveal?.reason == .userReveal else { return false }
      } else {
        guard !model.concealed, model.lastReveal?.reason == .identityReview else { return false }
      }
    }
    return true
  }

  /// Exercises launch failure handling without native moves or saved-state writes.
  static func verifyLaunchRecoveryBehavior(native: NativeMenuBarController) async -> Bool {
    let onReveal = native.onReveal
    let onExternalReveal = native.onExternalReveal
    let onMenuBarRowChange = native.onMenuBarRowChange
    defer {
      native.onReveal = onReveal
      native.onExternalReveal = onExternalReveal
      native.onMenuBarRowChange = onMenuBarRowChange
    }

    func launchModel() -> AppModel {
      let model = AppModel(native: native, store: nil)
      model.permissionGranted = true
      model.scanComplete = true
      model.layout.items = [SavedItem(id: "example.fixture", placement: .dropdown)]
      model.launchRestoreRunning = true
      return model
    }

    func finish(_ model: AppModel) async -> Bool {
      guard let task = model.operationTask else { return false }
      await task.value
      model.cancelScan()
      return !model.busy
    }

    for error in [NativeMenuActionError.inventoryUnavailable, .inputNotIdle,
      .inputInterrupted, .placementInterrupted] {
      let model = launchModel()
      var settingsOpened = false
      model.showSettings = { settingsOpened = true }
      model.runLayoutOperation(recovering: false) { _ in
        if error == .inventoryUnavailable {
          try Task.checkCancellation()
          model.accept(InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .incomplete,
            items: [], warnings: [],
            metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0)))
          try Task.checkCancellation()
        }
        throw error
      }
      guard await finish(model), !settingsOpened, let retry = model.reapplyNotBefore else {
        fputs("TRAYNOOK_LAUNCH_RECOVERY_NOT_RETRIED\n", stderr)
        return false
      }
      if error == .inventoryUnavailable {
        guard !model.scanComplete, !model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else {
          fputs("TRAYNOOK_LAUNCH_RECOVERY_USED_INCOMPLETE_SCAN\n", stderr)
          return false
        }
        model.accept(InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
          items: [], warnings: [],
          metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0)))
      }
      guard !model.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true),
        model.takeLayoutRecovery(now: retry, inputIsIdle: true),
        !model.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else {
        fputs("TRAYNOOK_LAUNCH_RECOVERY_NOT_RETRIED\n", stderr)
        return false
      }
      var retried = false
      model.runLayoutOperation(recovering: true) { _ in retried = true }
      guard await finish(model), retried, model.reapplyNotBefore == nil, !settingsOpened else {
        fputs("TRAYNOOK_LAUNCH_RECOVERY_DID_NOT_COMPLETE\n", stderr)
        return false
      }
    }

    for finalConcealment in [false, true] {
      let overlapping = launchModel()
      overlapping.runLayoutOperation(recovering: true) { _ in
        let frame = ItemFrame(x: 1108, y: 6.5, width: 24, height: 24)
        let boundary = ItemFrame(x: 1129, y: 7.5, width: 2, height: 22)
        if finalConcealment {
          let items = IdentityAssessor().classify([RawSourceItemObservation(runtimeID: "fixture:overlap",
            processIdentifier: 100, bundleIdentifier: "example.fixture", applicationName: "Fixture", role: "AXMenuBarItem",
            frame: frame, actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: 0)])
          try NativeMenuBarController.validateConcealment(items, allowedKeys: ["example.fixture"],
            boundary: boundary, safeFrame: ItemFrame(x: 956, y: -1, width: 772, height: 39))
        } else {
          _ = try NativeMenuBarController.checkedHiddenSide(frame, boundary: boundary)
        }
      }
      guard await finish(overlapping), let retry = overlapping.reapplyNotBefore,
        !overlapping.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true),
        overlapping.takeLayoutRecovery(now: retry, inputIsIdle: true) else {
        fputs("TRAYNOOK_BOUNDARY_OVERLAP_DROPPED_RECOVERY\n", stderr)
        return false
      }
    }

    let cancelled = launchModel()
    cancelled.runLayoutOperation(recovering: false) { _ in
      cancelled.reveal()
      throw NativeMenuActionError.inventoryUnavailable
    }
    guard await finish(cancelled), cancelled.reapplyNotBefore == nil,
      cancelled.lastReveal?.reason == .userReveal else {
      fputs("TRAYNOOK_CANCELLED_LAUNCH_RECOVERY_RETRIED\n", stderr)
      return false
    }

    for inventoryRecovered in [false, true] {
      for error: Error in [CancellationError(), NativeMenuActionError.inventoryUnavailable] {
        let migrating = launchModel()
        migrating.concealed = true
        var revealed = false
        let onReveal = native.onReveal
        native.onReveal = {
          revealed = true
          onReveal?()
        }
        migrating.runOperation(deactivateApp: false) {
          migrating.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
          if inventoryRecovered { migrating.waitingForDisplayInventory = false }
          throw error
        }
        guard await finish(migrating), !revealed, migrating.lastReveal == nil,
          migrating.reapplyNotBefore == nil else {
          fputs("TRAYNOOK_DISPLAY_CANCELLATION_REVEALED_ITEMS\n", stderr)
          return false
        }
      }
    }

    let handedOff = launchModel()
    var observationPreserved = false
    handedOff.runOperation(deactivateApp: false) {
      observationPreserved = native.verifyDisplayChangeBehavior(afterScreenChange: {
        handedOff.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue)
        return handedOff.operationTask?.isCancelled == false
          && handedOff.watchPanel(dismissed: true)
          && handedOff.panelWatch != nil
      })
    }
    guard await finish(handedOff), observationPreserved else {
      fputs("TRAYNOOK_DISPLAY_CHANGE_LOST_HANDOFF_OBSERVATION\n", stderr)
      return false
    }
    handedOff.cancelPanelWatch()
    guard verifyRankedDisplayRecovery(native: native) else { return false }

    for (revealBefore, revealAfter, rowOnly) in [
      (false, false, false), (true, false, false), (false, true, false), (false, false, true),
    ] {
      let arranging = launchModel()
      arranging.launchRestoreRunning = false
      arranging.runLayoutOperation(recovering: false) { _ in
        arranging.applyingFullLayout = true
        defer { arranging.applyingFullLayout = false }
        native.reveal()
        if revealBefore { arranging.reveal() }
        if rowOnly { native.onMenuBarRowChange?() }
        else { arranging.environmentChanged(NSApplication.didChangeScreenParametersNotification.rawValue) }
        if revealAfter { arranging.reveal() }
        try Task.checkCancellation()
      }
      guard await finish(arranging), !arranging.concealed else { return false }
      if revealBefore || revealAfter {
        guard arranging.reapplyNotBefore == nil else { return false }
      } else {
        guard let retry = arranging.reapplyNotBefore,
          !arranging.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else {
          fputs("TRAYNOOK_DISPLAY_CHANGE_LOST_FULL_LAYOUT_RECOVERY\n", stderr)
          return false
        }
        arranging.scanComplete = true
        guard arranging.takeLayoutRecovery(now: retry, inputIsIdle: true) else { return false }
      }
    }

    let failed = launchModel()
    var settingsOpened = false
    var originalFailure: DiagnosticsReport.Event?
    failed.showSettings = { [weak failed] in
      settingsOpened = true
      originalFailure = failed?.lastReveal
    }
    failed.runLayoutOperation(recovering: false) { _ in throw NativeMenuActionError.responseTimedOut }
    guard await finish(failed), failed.reapplyNotBefore == nil, settingsOpened,
      failed.lastReveal == originalFailure, originalFailure?.reason == .operationFailure,
      originalFailure?.failure == "layout.responseTimedOut" else {
      fputs("TRAYNOOK_PERMANENT_LAUNCH_FAILURE_RETRIED\n", stderr)
      return false
    }
    let revalidation = launchModel()
    let original = DiagnosticsReport.Event(reason: .operationFailure,
      timestamp: Date(timeIntervalSince1970: 1_794_000_000), failure: "placement.failed",
      affectedBundles: ["example.refusing"])
    revalidation.runOperation(deactivateApp: false) {
      revalidation.lastReveal = original
      _ = revalidation.acceptScanStatus(InventorySnapshot(capturedAt: Date(), permission: .granted,
        completeness: .incomplete, items: [], warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0)))
      throw AppError.message("Private item label must not enter diagnostics")
    }
    guard await finish(revalidation), revalidation.lastReveal == original,
      !revalidation.diagnosticsReport().text.contains("Private item label") else {
      fputs("TRAYNOOK_DIAGNOSTICS_LOST_ORIGINAL_FAILURE\n", stderr)
      return false
    }
    let feedbackCases: [(Error?, Bool, Bool)] = [
      (NativeMenuActionError.inputNotIdle, true, true),
      (AppError.message("Activation feedback fixture"), true, true),
      (CancellationError(), true, false),
      (nil, true, false),
      (AppError.message("Background feedback fixture"), false, false),
    ]
    for (error, presentsFailure, shouldPresent) in feedbackCases {
      let model = AppModel(native: native, store: nil)
      var presentations = 0
      var presentedAfterCleanup = true
      var presentedMessage: String?
      model.showSettings = { [weak model] in
        presentations += 1
        presentedAfterCleanup = model?.busy == false && model?.operationTask == nil
        presentedMessage = model?.message
      }
      model.runOperation(revealOnFailure: false, deactivateApp: false,
        showSettingsOnFailure: presentsFailure) {
        if shouldPresent { model.dropdownOpened() }
        if let error { throw error }
      }
      guard await finish(model), presentations == (shouldPresent ? 1 : 0),
        presentedAfterCleanup, model.dropdownShown == shouldPresent,
        !shouldPresent || presentedMessage == error?.localizedDescription else {
        fputs("TRAYNOOK_ACTIVATION_FAILURE_FEEDBACK_FAILED\n", stderr)
        return false
      }
    }
    return true
  }

  /// Runs only in --smoke-test, before the actual UI model is created. No TCC
  /// requests or data writes: /dev/null cannot contain the test layout file.
  static func verifyRecoveryBehavior(native: NativeMenuBarController) -> Bool {
    let failing = AppModel(native: native,
      store: LayoutStore(url: URL(fileURLWithPath: "/dev/null/traynook-layout.json")))
    // Loading an invalid parent is already a recovery error. Clear it here
    // so this check exercises a failed write rather than the load guard.
    failing.recoveryRequired = false
    failing.message = nil
    failing.layout.items = [SavedItem(id: "example.fixture", placement: .dropdown)]
    failing.restoreAll()
    let saveError = L("Could not save layout. Check available disk space and folder permissions.")
    guard failing.recoveryRequired, failing.message == saveError else { return false }
    let denied = InventorySnapshot(capturedAt: Date(), permission: .denied, completeness: .incomplete,
      items: [], warnings: [], metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0))
    failing.accept(denied)
    guard failing.message == saveError else { return false }
    let navigation = AppModel(native: native, store: nil)
    navigation.accept(denied)
    guard navigation.selectedTab == 0, !navigation.attemptedLaunchRestore else {
      fputs("TRAYNOOK_PERMISSION_CHANGED_SETTINGS_TAB\n", stderr)
      return false
    }
    navigation.selectedTab = 2
    navigation.accept(denied)
    guard navigation.selectedTab == 2, !navigation.attemptedLaunchRestore else { return false }
    navigation.dropdownOpened()
    guard navigation.dropdownShown, !navigation.busy,
      !navigation.canEdit else { return false }
    navigation.dropdownClosed()
    let granted = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
      items: [], warnings: [], metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0))
    guard navigation.acceptScanStatus(granted), navigation.selectedTab == 2 else { return false }
    let stable = AppModel(native: native, store: nil)
    let windows = [StatusWindowState(processIdentifier: 10, windowIdentifier: 1,
      frame: ItemFrame(x: -100, y: 0, width: 24, height: 24), isOnscreen: false)]
    stable.accept(InventorySnapshot(capturedAt: Date(), permission: .granted, items: [],
      statusWindows: windows, warnings: [], metrics: granted.metrics))
    stable.layout.items = [SavedItem(id: "example.fixture", placement: .dropdown)]
    stable.concealed = true
    let stableIncomplete = InventorySnapshot(capturedAt: Date(), permission: .granted,
      completeness: .incomplete, items: [], statusWindows: windows, warnings: [], metrics: granted.metrics)
    for _ in 0..<8 {
      guard !stable.acceptScanStatus(stableIncomplete), stable.concealed,
        !stable.canEdit, stable.reapplyNotBefore == nil else {
        fputs("TRAYNOOK_UNCHANGED_WINDOWS_REVEALED\n", stderr)
        return false
      }
    }
    navigation.reveal()
    guard navigation.attemptedLaunchRestore else { return false }
    let recovering = AppModel(native: native, store: nil)
    recovering.layout.items = [SavedItem(id: "example.fixture", placement: .dropdown)]
    recovering.concealed = true
    let incomplete = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .incomplete,
      items: [], warnings: [], metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0))
    for _ in 0..<3 {
      guard !recovering.acceptScanStatus(incomplete), recovering.concealed,
        recovering.reapplyNotBefore == nil else { return false }
    }
    guard !recovering.acceptScanStatus(incomplete), !recovering.concealed,
      let retry = recovering.reapplyNotBefore,
      !recovering.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else {
      fputs("TRAYNOOK_INVENTORY_RECOVERY_NOT_SCHEDULED\n", stderr)
      return false
    }
    guard !recovering.acceptScanStatus(incomplete), recovering.reapplyNotBefore == retry else { return false }
    let complete = InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
      items: [], warnings: [], metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0))
    guard recovering.acceptScanStatus(complete),
      !recovering.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true),
      recovering.takeLayoutRecovery(now: retry, inputIsIdle: true),
      !recovering.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else { return false }
    recovering.environmentChanged("smoke check")
    recovering.reveal()
    guard recovering.reapplyNotBefore == nil else { return false }
    recovering.environmentChanged("smoke check")
    native.onExternalReveal?()
    guard recovering.reapplyNotBefore == nil else { return false }

    // A sibling recreated during the outage must still require identity review.
    func siblings(firstWindow: UInt32) -> [ClassifiedSourceItem] {
      IdentityAssessor().classify([firstWindow, 2].enumerated().map { index, window in
        RawSourceItemObservation(runtimeID: "10:\(index)", processIdentifier: 10,
          bundleIdentifier: "example.pair", applicationName: "Fixture", role: "AXMenuBarItem",
          frame: ItemFrame(x: 1100 + Double(index) * 24, y: 0, width: 24, height: 24), actions: ["AXPress"],
          metadata: LiveAccessibilityMetadata(), observedOrder: index, statusWindowIdentifier: window)
      })
    }
    recovering.layout.items = [SavedItem(id: "example.pair#w0", placement: .dropdown),
      SavedItem(id: "example.pair#w1", placement: .alwaysHidden)]
    recovering.previousItems = siblings(firstWindow: 1)
    recovering.reapplyNotBefore = .distantPast
    recovering.accept(InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
      items: siblings(firstWindow: 3), warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 2)))
    guard recovering.reapplyNotBefore == nil else { return false }

    let hiddenSource = RawSourceItemObservation(runtimeID: "10:0", processIdentifier: 10,
      bundleIdentifier: "example.hidden", applicationName: "Hidden fixture", role: "AXMenuBarItem",
      frame: ItemFrame(x: -100, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 0, isOnscreen: false, statusWindowIdentifier: 10)
    let returnedSource = RawSourceItemObservation(runtimeID: "20:0", processIdentifier: 20,
      bundleIdentifier: "example.bar", applicationName: "Menu Bar fixture", role: "AXMenuBarItem",
      frame: ItemFrame(x: 900, y: 0, width: 24, height: 24), actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(), observedOrder: 1, isOnscreen: false, statusWindowIdentifier: 20)
    for alreadyKnown in [true, false] {
      recovering.layout.items = [SavedItem(id: "example.hidden", placement: .dropdown)]
      if alreadyKnown { recovering.layout.items.append(SavedItem(id: "example.bar")) }
      recovering.previousItems = IdentityAssessor().classify([hiddenSource])
      recovering.reapplyNotBefore = .distantPast
      recovering.accept(InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
        items: IdentityAssessor().classify([hiddenSource, returnedSource]), warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 2)))
      guard recovering.layout.items.first(where: { $0.id == "example.bar" })?.placement == .menuBar,
        recovering.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else {
        fputs("TRAYNOOK_NEW_ITEM_DROPPED_RECOVERY\n", stderr)
        return false
      }
    }

    // Recovery is consumed before attempting native work. A transient failure
    // at any stage must re-arm it, while user actions and permanent errors stop.
    for error in [NativeMenuActionError.inputNotIdle, .inputInterrupted, .inventoryUnavailable] {
      recovering.retryLayoutRecovery(after: error, recovering: true)
      guard let retry = recovering.reapplyNotBefore,
        !recovering.takeLayoutRecovery(now: retry.addingTimeInterval(-1), inputIsIdle: true),
        recovering.takeLayoutRecovery(now: retry, inputIsIdle: true) else { return false }
      recovering.retryLayoutRecovery(after: error, recovering: false)
      guard recovering.reapplyNotBefore == nil else { return false }
    }
    recovering.retryLayoutRecovery(after: NativeMenuActionError.responseTimedOut, recovering: true)
    recovering.retryLayoutRecovery(after: CancellationError(), recovering: true)
    recovering.retryLayoutRecovery(after: AppError.message("placement mismatch"), recovering: true)
    guard recovering.reapplyNotBefore == nil else { return false }
    recovering.permissionGranted = false
    recovering.retryLayoutRecovery(after: NativeMenuActionError.inventoryUnavailable, recovering: true)
    guard recovering.reapplyNotBefore == nil else { return false }
    recovering.permissionGranted = true
    recovering.recoveryRequired = true
    recovering.retryLayoutRecovery(after: NativeMenuActionError.inventoryUnavailable, recovering: true)
    guard recovering.reapplyNotBefore == nil else { return false }
    recovering.recoveryRequired = false
    recovering.retryLayoutRecovery(after: NativeMenuActionError.inventoryUnavailable, recovering: true)
    recovering.reveal()
    guard recovering.reapplyNotBefore == nil else { return false }

    // Replacing an activation with no observed windows must retire the prior
    // watcher, just like either model-initiated or native-initiated reveals.
    // These no-op tasks never query windows or initiate a native interaction.
    func watcherCancelled(by action: () -> Void) -> Bool {
      let previous = Task { @MainActor in }
      recovering.panelWatch = previous
      action()
      let cancelled = previous.isCancelled && recovering.panelWatch == nil
      previous.cancel()
      recovering.panelWatch = nil
      return cancelled
    }
    guard watcherCancelled(by: { recovering.watchPanel() }),
      watcherCancelled(by: { recovering.reveal() }),
      watcherCancelled(by: { native.reveal() }),
      watcherCancelled(by: { native.onExternalReveal?() }) else {
      fputs("TRAYNOOK_STALE_PANEL_WATCHER\n", stderr)
      return false
    }
    guard verifyPreviewEditingBehavior(native: native) else {
      fputs("TRAYNOOK_PREVIEW_EDIT_FAILED\n", stderr)
      return false
    }
    return true
  }

  private static func verifyPreviewEditingBehavior(native: NativeMenuBarController) -> Bool {
    let editing = AppModel(native: native, store: nil)
    editing.permissionGranted = true
    editing.scanComplete = true
    let keys = ["example.first", "example.second", "example.third", "com.apple.fixture"]
    editing.items = IdentityAssessor().classify(keys.enumerated().map { index, key in
      RawSourceItemObservation(runtimeID: "\(index):0", processIdentifier: Int32(index + 10),
        bundleIdentifier: key, applicationName: key, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1100 + Double(index) * 24, y: 0, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index)
    })
    let original = SavedLayout(items: [
      SavedItem(id: keys[0], placement: .dropdown), SavedItem(id: "example.missing", placement: .dropdown),
      SavedItem(id: keys[1], placement: .dropdown), SavedItem(id: keys[2], placement: .dropdown),
      SavedItem(id: keys[3]),
    ])
    editing.layout = original
    var dropdownClosed = false
    editing.closeDropdown = { dropdownClosed = true }
    editing.setPlacement(keys[0], .dropdown)
    guard editing.layout == original, !editing.busy, !editing.undoManager.canUndo,
      !dropdownClosed else {
      editing.operationTask?.cancel()
      fputs("TRAYNOOK_PLACEMENT_NOOP_REFRESHED\n", stderr)
      return false
    }
    guard !editing.commitPreviewMove(keys[3], to: .dropdown),
      !editing.commitPreviewMove("example.unknown", to: .dropdown),
      !editing.commitPreviewMove(keys[0], to: .dropdown, before: "example.missing"),
      editing.layout == original, !editing.undoManager.canUndo,
      editing.commitPreviewMove(keys[2], to: .dropdown),
      !editing.undoManager.canUndo, !editing.busy else { return false }

    editing.undoManager.groupsByEvent = false
    editing.undoManager.beginUndoGrouping()
    let moved = editing.commitPreviewMove(keys[2], to: .dropdown, before: keys[0])
    editing.undoManager.endUndoGrouping()
    guard moved, editing.layout == original.moving(keys[2], to: .dropdown, before: keys[0]),
      editing.undoManager.canUndo, !editing.busy else { return false }
    editing.undoManager.undo()
    guard editing.layout == original, !editing.undoManager.canUndo, editing.undoManager.canRedo else { return false }
    editing.undoManager.redo()
    guard editing.layout == original.moving(keys[2], to: .dropdown, before: keys[0]),
      editing.undoManager.canUndo, !editing.undoManager.canRedo else { return false }
    editing.busy = true
    let before = editing.layout
    guard !editing.commitPreviewMove(keys[0], to: .dropdown, before: keys[2]),
      editing.layout == before else { return false }
    editing.busy = false
    editing.undoManager.beginUndoGrouping()
    defer { editing.undoManager.endUndoGrouping() }
    dropdownClosed = false
    editing.setPlacement(keys[0], .menuBar)
    defer { editing.operationTask?.cancel() }
    guard editing.busy, dropdownClosed, editing.message == nil,
      !editing.canEdit, !editing.canEditPlacement(keys[0]), editing.canEditPlacement(keys[1]),
      editing.pendingPlacementKeys == [keys[0]] else { return false }
    // Another row remains usable, and joins the same serialized operation.
    dropdownClosed = false
    editing.setPlacement(keys[1], .alwaysHidden)
    guard editing.pendingPlacementKeys == [keys[0], keys[1]], !dropdownClosed,
      !editing.canEditPlacement(keys[1]), editing.canEditPlacement(keys[2]),
      editing.layout.items.first(where: { $0.id == keys[0] })?.placement == .menuBar,
      editing.layout.items.first(where: { $0.id == keys[1] })?.placement == .alwaysHidden else { return false }
    let queued = editing.layout
    editing.setPlacement(keys[0], .dropdown)
    guard editing.layout == queued, editing.pendingPlacementKeys == [keys[0], keys[1]] else { return false }
    editing.reveal()
    editing.setPlacement(keys[2], .menuBar)
    return !editing.canEditPlacement(keys[2]) && editing.layout == queued
  }
}

enum AppError: LocalizedError {
  case message(String)
  var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}
