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
    didSet {
      guard layout != oldValue else { return }
      observationRevision &+= 1
      updateDropdownSelections()
    }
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
      updateDropdownSelections()
    }
  }
  private var inventory = InventoryIndex([])
  @Published var permissionGranted = false {
    didSet {
      guard permissionGranted != oldValue else { return }
      observationRevision &+= 1
      if permissionGranted { renewDropdownSelections() }
    }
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
  private(set) var pendingVisiblePlacements: [String: NativeMenuBarController.VisiblePlacement] = [:]
  private var automaticPlacementKeys: Set<String> = []
  @Published var concealed = false
  @Published private var visibleMirrors = Set<NativeMenuBarController.StatusWindowBinding>()
  private var mirrorRefresh = MirrorRefresh()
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
  private var rowUnavailableSince: ContinuousClock.Instant?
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
  // Only one layout operation can run. While its scan is suspended, collect
  // lifecycle changes. A nil set means the owner could not be identified.
  private var operationScanChanges: Set<String>? = []
  private let currentAccessibilityPermission: @MainActor () -> Bool
  private let inventoryService: InventoryService
  private let recoveryScheduler = RecoveryScheduler()
  private let diagnosticHistory: DiagnosticHistory
  private var lastDiagnosticInventory: (reason: DiagnosticHistory.Reason?, protectedTimeouts: Bool, recordedAt: Date)?
  private var recovery = LayoutRecovery.launch
  var reapplyNotBefore: Date? { recovery.deadline }
  var awaitingLayoutRecovery: Bool { recovery.pending }
  private var attemptedLaunchRestore: Bool { recovery != .launch }
  private var applyingFullLayout: Bool { recovery.applying }
  private var recoveringLayout: Bool { recovery.applying && recovery.watchesIdentities }
  private var launchRestoreRunning = false

  private func transition(to next: LayoutRecovery) {
    guard recovery != next else { return }
    if !next.watchesIdentities { pendingHiddenReturns.removeAll() }
    let oldDeadline = recovery.deadline
    // Internal progress (including launch → idle) must not invalidate an
    // unchanged dropdown. Views read only the deadline and pending action.
    if oldDeadline != next.deadline || recovery.pending != next.pending { objectWillChange.send() }
    recovery = next
    if let date = next.deadline, date != oldDeadline {
      scheduleRecovery(after: max(0.25, date.timeIntervalSinceNow))
    }
  }

  @Published private var sleeping = false
  @Published private var sessionInactive = false
  private var sessionSuspended: Bool { sleeping || sessionInactive }
  private var panelWatch: Task<Void, Never>?
  /// True while the dropdown is open; a promoted item waits until it closes.
  private(set) var dropdownShown = false
  @Published private(set) var activeProxyKey: String?
  @Published private(set) var observingMenu = false

  // Sizing can create commands even when the popover never appears.
  // Expiring that grid alone must not start a return or retire a newer grid.
  func invalidateDropdownPresentation(_ presentation: UUID) {
    guard presentation == dropdownPresentation else { return }
    dropdownPresentation = UUID()
    renewDropdownSelections()
  }

  func dropdownClosed() {
    invalidateDropdownPresentation(dropdownPresentation)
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
  private var hiddenWindows = HiddenWindowHistory()
  private var missingSiblingGroups = MissingSiblingGroups()
  private var rankedOwners: [Int32: NSRunningApplication] = [:]
  // The compact divider is revealed during preparation. Keep only the
  // new offscreen arrivals until this automatic recovery finishes.
  private var pendingHiddenReturns: [String: HiddenSourceRepair] = [:]
  private var hiddenSourceRepairs: [String: HiddenSourceRepair] = [:]
  // A slot can restrict a future move, but never authorizes one. It
  // carries no AX item, window or process across a missing observation.
  struct ClippedSlot {
    let order: Int
    var predecessors: Set<String>
    // A scoped edit also fixes the positions of offline Menu Bar items.
    // These keys restrict drop destinations only, never the native reorder.
    var reorderedKeys = Set<String>()
    var attempts = 0
    var notBefore = Date.distantPast
  }
  private var skippedReturns: [String: ClippedSlot] = [:]
  // A settled or expired mirror wait cannot be restarted by losing AX.
  // This is a veto only. It never supplies a target for a native operation.
  private var settledReturns: [String: ReturnWindow] = [:]
  private var concealmentRevision = 0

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
      // Native cleanup may collapse the divider outside a full layout.
      // An explicit reveal changes the intent before entering this callback.
      if self.recovery == .checking || self.recovery == .verified {
        self.transition(to: self.layout.hiddenKeys.isEmpty ? .idle : .waiting(Date(), .inventoryUnavailable))
      }
      self.observationRevision &+= 1
      self.inventoryService.cancelSourceRead()
      self.cancelPanelWatch()
      self.concealed = false
      self.resetUnsafeScans()
      self.visibleMirrors.removeAll()
      self.mirrorRefresh = MirrorRefresh()
      self.offscreenMenuBarKeys.removeAll()
      self.hiddenSourceRepairs.removeAll()
      self.skippedReturns.removeAll()
      self.settledReturns.removeAll()
      self.concealmentRevision &+= 1
      self.lastCompleteStatusWindows = nil
      self.waitingForDisplayInventory = false
      self.rankedDisplayCandidate = nil
      self.rankedDisplayScans = 0
      if self.nativeSetupMessage != nil { self.nativeSetupMessage = nil }
      if !self.nativeItemStates.isEmpty { self.nativeItemStates = [:] }
    }
    native.onExternalReveal = { [weak self] in
      self?.renewDropdownSelections()
      self?.recordReveal(.userReveal)
      self?.observationRevision &+= 1
      self?.cancelPanelWatch()
      self?.discardDeferredPlacements()
      self?.pendingMenuBarOrder = nil
      self?.transition(to: .temporary)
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

  /// A retained menu callback belongs to one continuous published binding.
  /// A later item can reuse every observable identifier after a gap.
  struct DropdownSelection: Identifiable {
    let id: UUID
    let item: ClassifiedSourceItem

    @MainActor static func updated(for layout: SavedLayout, inventory: InventoryIndex,
      previous: [String: Self]) -> [String: Self] {
      var next: [String: Self] = [:]
      for saved in layout.items where saved.placement == .dropdown {
        guard let item = inventory[saved.id] else { continue }
        let id: UUID
        if let prior = previous[saved.id],
          prior.item.manageability.status != .protected, item.manageability.status != .protected,
          NativeMenuBarController.preservesProxySelection(original: prior.item, current: item) {
          id = prior.id
        } else {
          id = UUID()
        }
        next[saved.id] = Self(id: id, item: item)
      }
      return next
    }
  }

  private(set) var dropdownPresentation = UUID()
  private var dropdownBindings: [String: DropdownSelection] = [:]

  private func updateDropdownSelections() {
    dropdownBindings = DropdownSelection.updated(for: layout, inventory: inventory, previous: dropdownBindings)
  }

  /// A menu command cannot survive an interruption or a choice from that
  /// same menu, even when the next inventory is identical.
  private func renewDropdownSelections() {
    dropdownBindings = DropdownSelection.updated(for: layout, inventory: inventory, previous: [:])
  }

  var dropdownSelections: [DropdownSelection] {
    layout.items.compactMap { dropdownBindings[$0.id] }
  }

  /// A dismissed hosting controller can still observe model changes. Never
  /// give its grid the commands prepared for the next presentation.
  func dropdownSelections(for presentation: UUID) -> [DropdownSelection] {
    presentation == dropdownPresentation ? dropdownSelections : []
  }

  func canActivate(_ selection: DropdownSelection) -> Bool {
    guard let key = selection.item.identity.persistentKey,
      dropdownBindings[key]?.id == selection.id else { return false }
    return canActivate(selection.item)
  }

  /// A cached proxy can request a fresh check. Only the native preparation
  /// scan can authorize moving or clicking its source.
  func canActivate(_ item: ClassifiedSourceItem) -> Bool {
    guard permissionGranted, !recoveryRequired, !sessionSuspended, !busy, !observingMenu,
      isManageable(item), let key = item.identity.persistentKey,
      layout.items.contains(where: { $0.id == key && $0.placement == .dropdown }),
      let current = liveItem(key) else { return false }
    return NativeMenuBarController.preservesProxySelection(original: item, current: current)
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
    layout.items.compactMap { dropdownBindings[$0.id]?.item }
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
      if inventory.windowOnlyBundles.contains(bundle) { return L("Protected — kept visible") }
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
    transition(to: .paused)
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
        self.invalidateRecoveryObservation()
        if self.concealed { await self.handleSlowInventory() }
        else {
          self.scanComplete = false
          self.message = NativeMenuActionError.inventoryUnavailable.localizedDescription
        }
        return
      }
      guard !Task.isCancelled, let self, self.pendingRefreshShowsProgress == nil else { return }
      let accepted = await self.acceptLatest(snapshot) {
        await service.poll(until: .now.advanced(by: .milliseconds(500)))
      }
      guard !Task.isCancelled, self.scanGeneration == generation else { return }
      if self.scanning { self.scanning = false }
      guard accepted, self.pendingRefreshShowsProgress == nil else { return }
      if self.takeLayoutRecovery(inputIsIdle: NativeMenuBarController.physicalInputIsIdle(recentMovement: true)) {
        modelLog.notice("re-applying the saved layout after a temporary reveal")
        self.resumeLayout()
      } else if self.deferredPlacements.isWaiting && self.canEdit {
        self.resumeDeferredPlacements()
      } else if !self.attemptedLaunchRestore && self.canApplyLayout && !self.dropdownShown {
        if self.layout.items.contains(where: { $0.placement != .menuBar }) {
          self.launchRestoreRunning = true
          self.resumeLayout()
        } else {
          self.transition(to: .idle)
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
    invalidateRecoveryObservation()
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
    // Both discovery and targeted reads can straddle a relayout. Only a horizontal
    // shift with every owner and visibility bit intact merits one more
    // full read. Keep the original deadline, baseline and refusal rules.
    if geometry?.change == .horizontal,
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
    var observedDisplay: UInt32?
    var proposedOwners: [String: Int32] = [:]

    func canPublish(_ snapshot: InventorySnapshot, for retry: LayoutRecovery.ObstacleRetry?,
      now: Date = Date()) -> Bool {
      retry?.accepts(snapshot, on: observedDisplay, hidden: hidden, now: now) ?? true
    }
  }

  /// Explicit native operations retain their synchronous fresh inspection.
  func accept(_ snapshot: InventorySnapshot) {
    observationRevision &+= 1
    guard let prepared = prepareInventory(snapshot) else { return }
    let inspection = native.inspect(prepared.observed, proposing: prepared.proposedOwners)
    // A discarded retry must not reconcile new keys into the saved layout
    // or replace the last accepted identities used by the next poll.
    guard prepared.canPublish(snapshot, for: recovery.obstacleRetry) else {
      scanComplete = false
      return
    }
    applyInventory(prepared, inspection: inspection)
  }

  private func acceptPermissionLoss(_ snapshot: InventorySnapshot?) {
    accept(InventorySnapshot(capturedAt: Date(), permission: .denied, completeness: .incomplete,
      items: [], warnings: [], metrics: snapshot?.metrics
        ?? ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0)))
  }

  /// Polling suspends for metadata without blocking scrolling or native actions.
  @discardableResult func acceptLatest(_ snapshot: InventorySnapshot,
    rescan: (@MainActor () async -> InventorySnapshot?)? = nil) async -> Bool {
    observationRevision &+= 1
    guard !busy, !Task.isCancelled, !sessionSuspended else { return false }
    guard Date().timeIntervalSince(snapshot.capturedAt) <= 3 else {
      invalidateRecoveryObservation()
      recordInventoryDiagnostic(snapshot)
      scanComplete = false
      if concealed { await verifyConcealmentDuringInventoryFailure(.staleSnapshot) }
      else { message = NativeMenuActionError.inventoryUnavailable.localizedDescription }
      return false
    }
    // An incomplete poll may exit before the post-inspection permission check.
    // A cached grant also cannot reinstate access while inspection is pending.
    if snapshot.permission == .granted, !permissionGranted || snapshot.layoutReadiness == .unavailable,
      !currentAccessibilityPermission() {
      acceptPermissionLoss(snapshot)
      return true
    }
    guard let prepared = prepareInventory(snapshot, publishCompletion: false) else { return true }
    let revision = observationRevision
    let generation = scanGeneration
    func isCurrent() -> Bool {
      !Task.isCancelled && !busy && revision == observationRevision && generation == scanGeneration
    }
    let result = await InventoryService.inspect(isCurrent: {
      concealed && isCurrent()
        && Date().timeIntervalSince(snapshot.capturedAt) <= 3
    }, read: { await native.inspectLatest(prepared.observed, proposing: prepared.proposedOwners) })
    guard isCurrent() else { return false }
    guard currentAccessibilityPermission() else {
      acceptPermissionLoss(snapshot)
      return true
    }
    let geometryUnavailable = L("Menu-bar geometry could not be verified. Items are revealed; the saved layout is applied again shortly.")
    let inventoryUnavailable = NativeMenuActionError.inventoryUnavailable.localizedDescription
    let isFresh = Date().timeIntervalSince(snapshot.capturedAt) <= 3
    guard case .success(let inspection) = result, isFresh else {
      invalidateRecoveryObservation()
      scanComplete = false
      if concealed {
        if isFresh, case .failure(let refusal) = result {
          // Re-reading the old window IDs can never validate a Control
          // Center icon that really toggled. Give a new, complete poll one
          // chance to pass the entire inspection with the new visibility.
          if refusal.controlCenterVisibilityChanged, let rescan, unsafeScans == 0,
            !waitingForDisplayInventory, pendingRefreshShowsProgress == nil {
            let fresh = await rescan()
            guard isCurrent(), concealed, pendingRefreshShowsProgress == nil else { return false }
            if let fresh, fresh.capturedAt > snapshot.capturedAt, fresh.layoutReadiness == .complete,
              currentAccessibilityPermission(), Self.controlCenterRelayout(from: snapshot, to: fresh) {
              return await acceptLatest(fresh)
            }
          }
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
    if !busy, !concealed, !recoveryRequired, case .obstructed = recovery {
      transition(to: recovery.observing(snapshot, on: prepared.observedDisplay, hidden: layout.hiddenKeys))
    }
    return true
  }

  private func invalidateRecoveryObservation() {
    if recovery == .verified { transition(to: .checking) }
    if case .obstructed = recovery { transition(to: recovery.observing(nil, on: nil, hidden: [])) }
  }

  static func controlCenterRelayout(from old: InventorySnapshot, to new: InventorySnapshot) -> Bool {
    guard let before = old.statusWindows, let after = new.statusWindows, before.count == after.count,
      Set(before.map(\.windowIdentifier)).count == before.count else { return false }
    let controls = Set(old.items.filter { $0.observation.bundleIdentifier == "com.apple.controlcenter" }
      .map(\.observation.processIdentifier))
    var changed = false
    for (a, b) in zip(before, after) {
      guard a.windowIdentifier == b.windowIdentifier, a.processIdentifier == b.processIdentifier,
        a.frame.isUsable, b.frame.isUsable, a.frame.y == b.frame.y,
        a.frame.height == b.frame.height, a.frame.width == b.frame.width else { return false }
      if a.isOnscreen != b.isOnscreen {
        guard controls.contains(a.processIdentifier) else { return false }
        changed = true
      } else if a.menuBarRow != b.menuBarRow { return false }
    }
    return changed
  }

  func prepareInventory(_ snapshot: InventorySnapshot, publishCompletion: Bool = true) -> PreparedInventory? {
    guard !sessionSuspended else { return nil }
    let displayRevision = displayChangeRevision
    let observedDisplay = native.updateInventoryDisplay(snapshot).display
    // This scan captured native windows before AX discovered the new row.
    guard displayRevision == displayChangeRevision else { return nil }
    let firstSnapshot = !hasAcceptedSnapshot
    hasAcceptedSnapshot = true
    let recordingGranted = ProxyImageCapture.isAuthorized
    if screenRecordingGranted != recordingGranted { screenRecordingGranted = recordingGranted }
    if concealed != native.isConcealed { concealed = native.isConcealed }
    guard acceptScanStatus(snapshot, firstSnapshot: firstSnapshot, publishCompletion: publishCompletion) else { return nil }
    let observed = snapshot.items.filter { $0.observation.bundleIdentifier != ownBundle }
    // A popover can postpone the launch restore across several accepted
    // polls. The first is a baseline. Later polls can observe real arrivals.
    let watchingLayout = hiddenWindows.watches(recovery, concealed: concealed)
    let hidden = layout.hiddenKeys
    let changes = watchingLayout ? Self.keyedChanges(from: previousItems, to: observed,
      survivingGroups: missingSiblingGroups.possibleSurvivors(in: snapshot),
      continuingHiddenWindow: { hiddenWindows.contains($0, hidden: hidden) }) : []
    let known = Set(layout.items.map(\.id))
    // A background inspection can suspend, fail or be superseded. Only its
    // own geometry calculation may see these bindings until acceptance.
    var prepared = PreparedInventory(observed: observed, statusWindows: snapshot.statusWindows,
      changes: changes, known: known, hidden: hidden, observedDisplay: observedDisplay)
    if concealed { prepared.proposeHiddenOwners(current: native.concealedSourcePIDs) }
    return prepared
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
        && $0.change.kind != .removed && !$0.survivorsMayRekey }),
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
    let verifiedVisible = changes.isEmpty && hiddenSourceRepairs.isEmpty && skippedReturns.isEmpty
      ? [] : Self.verifiedVisibleSourceKeys(observed, inspection: inspection)
    if nativeSetupMessage != inspection.setupMessage { nativeSetupMessage = inspection.setupMessage }
    if nativeItemStates != inspection.items { nativeItemStates = inspection.items }
    if let order = inspection.menuBarOrder, menuBarPreviewOrder != order { menuBarPreviewOrder = order }
    // Polling diff: hidden sources rebind, other additions reconcile, and
    // ambiguity affecting hidden placements stops even an ongoing recovery.
    let returning = reviewChanges.isEmpty
      ? stageMenuBarReturns(in: prepared, inspection: inspection, verifiedVisible: verifiedVisible) : []
    // Before the launch restore there is nothing to reveal, but a newly
    // ambiguous hidden assignment still needs review.
    let triggers = recovery == .launch && !concealed ? reviewChanges : changes.filter {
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
    // Only the inventory we publish may change the owners used by actions.
    if concealed {
      for (key, pid) in prepared.proposedOwners { native.adoptProcess(key: key, pid: pid) }
    }
    missingSiblingGroups.record(prepared, previous: previousItems)
    hiddenWindows.record(prepared, readiness: layoutReadiness)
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
    let previousWindows = lastCompleteStatusWindows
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
    if pendingMenuBarOrder != nil, canEdit, !dropdownShown, !native.hasPendingActivation {
      resumeMenuBarOrder(after: inspection)
    }
    if !concealed && (recovery.watchesIdentities || recovery == .launch) {
      // Only a verified singleton can start a wait. Another owner's
      // protected placeholder does not invalidate that binding.
      pendingHiddenReturns = layoutReadiness == .unavailable
        ? [:] : Self.offscreenReturns(in: prepared, retaining: pendingHiddenReturns)
    }
    repairReturnedHiddenSources(changes, inspection: inspection, hidden: hidden, verifiedVisible: verifiedVisible)
    if !visibleMirrors.isEmpty { lastCompleteStatusWindows = nil }
    if recovery == .checking || recovery == .verified {
      let verified = concealed && scanComplete && !busy && unsafeScans == 0 && !waitingForDisplayInventory
        && !native.hasPendingActivation && visibleMirrors.isEmpty && offscreenMenuBarKeys.isEmpty
        && hiddenSourceRepairs.isEmpty && inspection.expandedBoundary != nil
        && Self.verifiedHiddenWindows(hidden: hidden, items: observed, before: previousWindows,
          after: prepared.statusWindows, inspection: inspection)
      transition(to: verified ? .verified : .checking)
    }
  }

  /// Verify the live hidden owners independently of a successful expansion.
  /// Closed owners have no measurable window. Never credit an unidentified copy.
  static func verifiedHiddenWindows(hidden: Set<String>, items: [ClassifiedSourceItem],
    before: [StatusWindowState]?, after: [StatusWindowState]?,
    inspection: NativeMenuBarController.Inspection) -> Bool {
    let bundles = Set(hidden.map(bundle(ofKey:)))
    var bound: [String: Int32] = [:]
    for item in items where item.observation.bundleIdentifier.map(bundles.contains) == true {
      guard let key = item.identity.persistentKey else { return false }
      if hidden.contains(key) {
        guard item.manageability.status != .protected, item.observation.isOnscreen == false,
          inspection.items[item.observation.runtimeID]?.behindBoundary == true,
          bound.updateValue(item.observation.processIdentifier, forKey: key) == nil else { return false }
      }
    }
    return !bound.isEmpty && NativeMenuBarController.verifiedConcealmentBaseline(before: before,
      after: after, items: items, concealedSources: bound) != nil
  }

  private func updateVisibleMirrors(_ mirrors: Set<NativeMenuBarController.StatusWindowBinding>) {
    if mirrors != visibleMirrors { visibleMirrors = mirrors }
    // Retry a blocked refresh on the next observation, even if the same
    // copies are still visible. No timer or source movement is needed.
    mirrorRefresh.update(visible: mirrors, refresh: native.refreshConcealedMirrors)
  }

  // A protected timeout for another app need not reveal the section. Dispatch
  // still waits for a complete scan, verified display geometry and closed menus.
  private func stageMenuBarReturns(in prepared: PreparedInventory,
    inspection: NativeMenuBarController.Inspection, verifiedVisible: Set<String>, now: Date = Date()) -> Set<String> {
    guard concealed, layoutReadiness != .unavailable, !recoveryRequired,
      let boundary = inspection.expandedBoundary else { return [] }
    let candidates = prepared.changes.filter { change in
      // AX can report a different identifier on a known window as a
      // creation. Consult the existing wait before allowing a full reveal.
      guard change.isSourceReturn || (change.change.kind == .created && change.sameWindowReidentified),
        let key = change.key else { return false }
      return prepared.known.contains(key) && !prepared.hidden.contains(key)
        && !verifiedVisible.contains(key) && deferredPlacements.requests[key] == nil
    }
    guard !candidates.isEmpty || !settledReturns.isEmpty else { return [] }
    let current = InventoryIndex(prepared.observed)
    // A copy can appear without changing the AX inventory. Observe it
    // while the original is still bound, before a display switch loses AX.
    var occupied = Set<String>()
    var returns = Set<String>()
    if let windows = prepared.statusWindows {
      for (key, var settled) in settledReturns {
        let item = current[key]
        settled.observe(item, boundary: boundary, windows: windows, complete: scanComplete)
        // An incomplete poll cannot confirm the last copy's departure.
        if settled.blocksNewReturn(in: windows, pending: &hiddenSourceRepairs[key]) || !settled.ids.isEmpty {
          occupied.insert(key)
        }
        let replacing = candidates.contains {
          $0.key == key && $0.isSourceReturn && $0.change.currentRuntimeID == item?.observation.runtimeID
        }
        if settled.blocked != nil || replacing {
          let eligible = prepared.known.contains(key) && !prepared.hidden.contains(key)
            && !current.isUnresolved(key, bundle: key) && deferredPlacements.requests[key] == nil
            && hiddenSourceRepairs[key] == nil
          let offscreen = eligible ? item.flatMap {
            NativeMenuBarController.isOffscreenReturn($0, boundary: boundary, windows: windows) ? $0 : nil
          } : nil
          settled.trackReplacement(offscreen, returning: replacing, now: now)
        }
        settledReturns[key] = settled.ids.isEmpty ? nil : settled
        // AX may have switched before this window-only exit. Recheck
        // the current singleton and keep the original deadline.
        if settled.ids.isEmpty, let blocked = settled.blocked, let item {
          returns.insert(key)
          guard let deadline = blocked.deadline,
            HiddenSourceRepair.hasSingleBinding(item, in: prepared.observed, windows: windows) else {
            settledReturns[key] = ReturnWindow(item)
            continue
          }
          var repair = HiddenSourceRepair.returning(item, slot: skippedReturns[key])
          repair.replacesLanding = true
          repair.awaitingVisibilityUntil = deadline
          hiddenSourceRepairs[key] = repair
        }
      }
    }
    for change in candidates {
      guard let key = change.key, !returns.contains(key), let item = current[key],
        item.observation.runtimeID == change.change.currentRuntimeID else { continue }
      let offscreen = NativeMenuBarController.isOffscreenReturn(item, boundary: inspection.expandedBoundary,
        windows: prepared.statusWindows)
      // Two windows can alternate as the sole AX item. A verified
      // offscreen rival cannot displace a still-present landing. Keep
      // the normal safety checks for a visible or unmeasured copy.
      if offscreen && occupied.contains(key) {
        returns.insert(key)
        continue
      }
      let pending = hiddenSourceRepairs[key]
      let settled = settledReturns[key]?.matches(item) == true
      let mirrors = offscreen ? [] : Self.returnMirrorIDs(item, boundary: boundary, windows: prepared.statusWindows)
      let retain = pending?.retainsReturn(for: item, mirrors: mirrors) == true
      let settlingMirror = !mirrors.isEmpty && (retain || skippedReturns[key] != nil || settled)
      // A returning AX record alone cannot replace the original identifier
      // or authorize a second wait. Still require a safe, measured row.
      if offscreen || settlingMirror, settled || pending?.blocksRebinding(to: item, mirrors: mirrors) == true {
        returns.insert(key)
        continue
      }
      // Reidentification alone must never start or replace a repair.
      guard change.isSourceReturn else { continue }
      if change.change.kind == .runtimeMetadataChanged, let pending {
        // AX follows the active display. A pending return can follow its
        // verified primary while a visible copy still vetoes dispatch. Keep
        // the original order, deadline and attempts across the switch.
        guard waitingForDisplayInventory, !pending.toHidden,
          NativeMenuBarController.preservesSourceIdentity(original: pending.source, current: item),
          offscreen || settlingMirror
        else { continue }
        hiddenSourceRepairs[key]?.source = item
      } else if offscreen || settlingMirror {
        // A relaunch can replace the process between polls or disappear
        // for a poll. Rebind the verified singleton without letting it
        // overtake an earlier clipped return or reset its retry budget.
        if retain {
          // A different process may still overlap the previous owner's
          // windows. Resolve that wait on every accepted poll below.
          if pending?.waitingForOtherProcess(than: item) != true {
            hiddenSourceRepairs[key]?.source = item
          }
        } else {
          hiddenSourceRepairs[key] = HiddenSourceRepair.returning(item, slot: skippedReturns[key])
        }
      } else {
        // A recreated primary may settle before its mirror. Remember the
        // exact window briefly, without authorizing a move across a visible copy.
        if change.windowReplaced, !waitingForDisplayInventory, pending == nil, !mirrors.isEmpty {
          hiddenSourceRepairs[key] = HiddenSourceRepair(source: item, toHidden: false,
            awaitingVisibilityUntil: Date().addingTimeInterval(7))
        }
        continue
      }
      returns.insert(key)
    }
    if !returns.isEmpty {
      modelLog.notice("keeping the divider expanded for \(returns.count) returning Menu Bar items")
    }
    return returns
  }

  static func returnMirrorIDs(_ item: ClassifiedSourceItem, boundary: ItemFrame?,
    windows: [StatusWindowState]?) -> Set<UInt32> {
    guard let key = item.identity.persistentKey, item.observation.isOnscreen == false,
      NativeMenuBarController.primaryBehindDivider(item, boundary: boundary, windows: windows) != nil
    else { return [] }
    return Set(NativeMenuBarController.visibleHiddenMirrors(items: [item], hidden: [key],
      windows: windows, boundary: boundary).map(\.id))
  }

  /// A display interruption can leave the very same windows behind the
  /// divider, with no relaunch or window replacement to trigger a repair.
  func rememberInterruptedReturns(_ remaining: [ClassifiedSourceItem]) {
    for (index, item) in remaining.enumerated() {
      guard let key = item.identity.persistentKey, key == item.observation.bundleIdentifier,
        layout.items.contains(where: { $0.id == key && $0.placement == .menuBar }) else { continue }
      hiddenSourceRepairs[key] = HiddenSourceRepair(source: item, toHidden: false, clippedReturnOrder: index)
    }
  }

  /// Keep the original deadline across launch, wake and operation reads.
  /// Only a new, individually bound singleton can enter this wait.
  static func offscreenReturns(in sample: PreparedInventory, retaining pending: [String: HiddenSourceRepair],
    now: Date = Date()) -> [String: HiddenSourceRepair] {
    guard let windows = sample.statusWindows,
      !inventoryRequiresReview(sample.changes, hidden: sample.hidden) else { return [:] }
    let returned = returnedHiddenKeys(sample.changes, hidden: sample.hidden)
    guard !pending.isEmpty || !returned.isEmpty else { return [:] }
    let index = InventoryIndex(sample.observed)
    var result: [String: HiddenSourceRepair] = [:]
    for key in returned.union(pending.keys) where sample.hidden.contains(key) {
      guard let item = index[key] else {
        result[key] = pending[key]?.waitingWithoutAX(in: sample.observed, windows: windows, now: now)
        continue
      }
      guard key == item.observation.bundleIdentifier, !key.hasPrefix("com.apple."),
        item.manageability.status != .protected, item.observation.role == "AXMenuBarItem",
        item.observation.isOnscreen == false,
        HiddenSourceRepair.hasSingleBinding(item, in: sample.observed, windows: windows) else { continue }
      if let old = pending[key], old.matches(item), let deadline = old.awaitingVisibilityUntil, now < deadline {
        result[key] = old
      } else if returned.contains(key) {
        result[key] = HiddenSourceRepair(source: item, awaitingVisibilityUntil: now.addingTimeInterval(7))
      }
    }
    return result
  }

  // A relaunch can fill a pending or skipped slot without a drag. Protect
  // the window that actually landed, retaining known copies only if linked.
  static func visibleReturnLanding(_ key: String, inventory: InventoryIndex,
    repair: HiddenSourceRepair?, skipped: Bool) -> ReturnWindow? {
    guard repair?.toHidden == false || (repair == nil && skipped),
      let item = inventory[key], item.manageability.status != .protected,
      item.observation.isOnscreen == true else { return nil }
    if let prior = repair?.returnWindow, prior.matches(item) { return prior }
    return ReturnWindow(item)
  }

  // An ordinary relaunch can overtake the left neighbours of a skipped
  // insertion. Keep those neighbours together when the saved order also
  // puts them first. The live row still determines the actual drop edge.
  static func returnPredecessors(for key: String, repair: HiddenSourceRepair,
    slots: [String: ClippedSlot], layout: SavedLayout) -> Set<String>? {
    if let slot = slots[key] { return slot.predecessors }
    guard !repair.toHidden, repair.clippedReturnOrder == nil,
      repair.replacesLanding || !slots.isEmpty || !repair.reorderedKeys.isEmpty,
      let index = layout.items.firstIndex(where: { $0.id == key && $0.placement == .menuBar }) else { return nil }
    let earlier = Set(layout.items[..<index].filter { $0.placement == .menuBar }.map(\.id))
    // A replacement takes the saved position of the item that already
    // landed. A fresh row still determines where the visible prefix ends.
    if repair.replacesLanding { return earlier }
    var peers = repair.reorderedKeys.intersection(earlier)
    for (other, slot) in slots {
      if slot.reorderedKeys.contains(key) {
        // A third owner may precede this slot, or follow a sibling that
        // has already landed and no longer has a slot of its own.
        peers.formUnion(slot.reorderedKeys.intersection(earlier))
      } else if earlier.contains(other) && !slot.predecessors.contains(key) {
        peers.formUnion(slot.predecessors.intersection(earlier))
      }
    }
    return peers.isEmpty ? nil : peers
  }

  // A menu or a display change can delay an ordinary return past the
  // final landing. Keep the edit only for repairs already in flight.
  // Undo can change the order, so carry keys, never a drop edge or a slot.
  private static func retireSlots(_ keys: Set<String>, repairs: inout [String: HiddenSourceRepair],
    slots: inout [String: ClippedSlot]) {
    for key in keys {
      guard let slot = slots.removeValue(forKey: key), !slot.reorderedKeys.isEmpty else { continue }
      for peer in repairs.keys where slot.reorderedKeys.contains(peer) && !keys.contains(peer) {
        guard let repair = repairs[peer], !repair.toHidden, !repair.replacesLanding,
          repair.clippedReturnOrder == nil else { continue }
        repairs[peer]?.reorderedKeys.formUnion(slot.reorderedKeys)
      }
    }
  }

  static func noteLandedReturns(_ visible: Set<String>, repairs: inout [String: HiddenSourceRepair],
    slots: inout [String: ClippedSlot]) {
    retireSlots(visible, repairs: &repairs, slots: &slots)
    guard let landed = visible.compactMap({ repairs[$0]?.clippedReturnOrder }).max(), landed > 0 else { return }
    let orders = repairs.compactMapValues(\.clippedReturnOrder)
    for (key, order) in orders where order < landed && !visible.contains(key) && slots[key] == nil {
      slots[key] = ClippedSlot(order: order, predecessors: Set(orders.compactMap { $1 > order ? $0 : nil }))
    }
  }

  func repairReturnedHiddenSources(_ changes: [KeyedChange], inspection: NativeMenuBarController.Inspection,
    hidden: Set<String>, verifiedVisible: Set<String>, now: Date = Date()) {
    guard concealed, !recoveryRequired,
      !changes.isEmpty || !hiddenSourceRepairs.isEmpty || !skippedReturns.isEmpty else { return }
    if !verifiedVisible.isEmpty, !hiddenSourceRepairs.isEmpty || !skippedReturns.isEmpty {
      // Read slots before removing them. Finish all verified returns before
      // an expired neighbour can cancel dependent insertions on this poll.
      let visible = verifiedVisible.subtracting(hidden)
      for key in visible {
        guard let landing = Self.visibleReturnLanding(key, inventory: inventory,
          repair: hiddenSourceRepairs[key], skipped: skippedReturns[key] != nil) else { continue }
        settledReturns[key] = landing
        observeSettledReturn(key, item: inventory[key], boundary: inspection.expandedBoundary)
      }
      Self.noteLandedReturns(visible, repairs: &hiddenSourceRepairs, slots: &skippedReturns)
      for key in visible where hiddenSourceRepairs[key]?.toHidden == false {
        hiddenSourceRepairs.removeValue(forKey: key)
      }
    }
    var missingReturns: [String: (order: Int, waiting: Bool)] = [:]
    for key in hiddenSourceRepairs.keys {
      // Expiry can remove dependent insertions during this same poll.
      // Never resume a cancelled neighbour from the old dictionary value.
      guard var repair = hiddenSourceRepairs[key] else { continue }
      let current = liveItem(key)
      if repair.resumeDeferredReturn(for: current, boundary: inspection.expandedBoundary,
        windows: lastCompleteStatusWindows) {
        hiddenSourceRepairs[key] = repair
      }
      if let current, repair.waitingForOtherProcess(than: current) {
        guard repair.replaceWaitingOwner(with: current, boundary: inspection.expandedBoundary,
          windows: lastCompleteStatusWindows) else {
          // A competing AX item cannot authorize a drag or restart the clock.
          if let deadline = repair.awaitingVisibilityUntil, now >= deadline {
            stopWaitingForReturn(key, repair: repair)
          }
          continue
        }
        hiddenSourceRepairs[key] = repair
      }
      if repair.toHidden, hidden.contains(key), current == nil {
        hiddenSourceRepairs[key] = repair.waitingWithoutAX(in: items, windows: lastCompleteStatusWindows, now: now)
        continue
      }
      guard let item = current, hidden.contains(key) == repair.toHidden else {
        // A missing AX item can let a neighbour return without resetting
        // this window's original mirror deadline or changing its identity.
        let waiting = repair.waitingWindow.map { $0.isPresent(in: lastCompleteStatusWindows ?? []) } == true
        if waiting, let deadline = repair.awaitingVisibilityUntil, now >= deadline {
          stopWaitingForReturn(key, repair: repair)
          continue
        }
        if layout.items.contains(where: { $0.id == key && $0.placement == .menuBar }) {
          if let order = repair.clippedReturnOrder {
            missingReturns[key] = (order, waiting)
            continue
          }
          // No insertion slot is needed to keep a recreated window's
          // bounded wait while its AX item is missing.
          if waiting { continue }
        }
        hiddenSourceRepairs.removeValue(forKey: key)
        continue
      }
      if repair.toHidden {
        if !isManageable(item) || !repair.matches(item)
          || (repair.hadAXGap && !HiddenSourceRepair.hasSingleBinding(item, in: items, windows: lastCompleteStatusWindows))
          || (repair.verifiedVisibilityDeadline != nil && item.observation.isOnscreen != true) {
          hiddenSourceRepairs.removeValue(forKey: key)
        } else if let deadline = repair.awaitingVisibilityUntil {
          if now >= deadline {
            hiddenSourceRepairs.removeValue(forKey: key)
          } else if verifiedVisible.contains(key) {
            hiddenSourceRepairs[key]?.confirmVisibility()
          }
        } else if inspection.items[item.observation.runtimeID]?.behindBoundary == true {
          hiddenSourceRepairs.removeValue(forKey: key)
        }
      } else if let deadline = repair.awaitingVisibilityUntil {
        if repair.matches(item) {
          let copies = Self.returnMirrorIDs(item, boundary: inspection.expandedBoundary, windows: lastCompleteStatusWindows)
          hiddenSourceRepairs[key]?.observeReturnWindows(mirrors: copies, in: lastCompleteStatusWindows)
        }
        if now >= deadline || !repair.matches(item) {
          stopWaitingForReturn(key, repair: repair)
          observeSettledReturn(key, item: item, boundary: inspection.expandedBoundary)
        } else if scanComplete, NativeMenuBarController.isOffscreenReturn(item,
          boundary: inspection.expandedBoundary, windows: lastCompleteStatusWindows) {
          hiddenSourceRepairs[key]?.confirmVisibility()
        }
      } else if !repair.matches(item) || repair.needsSafetyReveal
        || !NativeMenuBarController.isOffscreenReturn(item, boundary: inspection.expandedBoundary,
          windows: lastCompleteStatusWindows) {
        // A newly attached row can lag the original during expansion.
        // Give the same bound source the usual mirror settling interval.
        let copies = Self.returnMirrorIDs(item, boundary: inspection.expandedBoundary, windows: lastCompleteStatusWindows)
        if repair.clippedReturnOrder != nil, !repair.needsSafetyReveal, repair.matches(item), !copies.isEmpty {
          // A spent return already requires Retry. A measured copy still
          // vetoes input, but cannot turn an interruption into a refusal.
          if !repair.exhausted {
            hiddenSourceRepairs[key]?.observeReturnWindows(mirrors: copies, in: lastCompleteStatusWindows)
            hiddenSourceRepairs[key]?.awaitingVisibilityUntil = now.addingTimeInterval(7)
          }
          continue
        }
        revealForInventoryRecovery(.identityChanged, affectedBundles: [Self.bundle(ofKey: key)])
        return
      }
    }
    for key in Self.returnedHiddenKeys(changes, hidden: hidden) {
      guard hiddenSourceRepairs[key] == nil, let item = liveItem(key), isManageable(item),
        let id = item.observation.statusWindowIdentifier, id > 0 else { continue }
      // WindowServer can publish an offscreen window before the application
      // orders it in. Watch that window for two normal polling intervals.
      var repair = HiddenSourceRepair(source: item, awaitingVisibilityUntil: now.addingTimeInterval(7))
      if verifiedVisible.contains(key) { repair.confirmVisibility() }
      hiddenSourceRepairs[key] = repair
    }
    guard canApplyLayout, !dropdownShown, !native.hasPendingActivation else { return }
    // Leftmost insertions must resume right to left. Wait for the next
    // inventory to confirm each return before starting the following one.
    let nextReturn = hiddenSourceRepairs.compactMap { key, repair in
      missingReturns[key] == nil ? repair.clippedReturnOrder : nil
    }.min()
    // A complete scan can skip a closed app. If its next verified return
    // comes after a left neighbour landed, it must not jump ahead of it.
    if scanComplete, !missingReturns.isEmpty {
      let slots = hiddenSourceRepairs.compactMapValues(\.clippedReturnOrder)
      for (key, missing) in missingReturns where missing.order < (nextReturn ?? Int.max) {
        guard let repair = hiddenSourceRepairs[key] else { continue }
        if !missing.waiting { hiddenSourceRepairs.removeValue(forKey: key) }
        let order = missing.order
        let predecessors = Set(slots.compactMap { $1 > order ? $0 : nil })
        if !predecessors.isEmpty || repair.notBefore != .distantPast || skippedReturns[key] != nil {
          skippedReturns[key] = repair.skipping(order: order, predecessors: predecessors, prior: skippedReturns[key])
        }
      }
    }
    for key in hiddenSourceRepairs.keys.sorted() {
      guard let repair = hiddenSourceRepairs[key], repair.canAttempt(now: now),
        repair.toHidden ? verifiedVisible.contains(key) : scanComplete else { continue }
      if let order = repair.clippedReturnOrder, order != nextReturn { continue }
      let placement: NativeMenuBarController.VisiblePlacement = Self.returnPredecessors(for: key,
        repair: repair, slots: skippedReturns, layout: layout).map { peers in
          .afterClippedPeers(repair.clippedReturnOrder == nil
            ? peers.filter { liveItem($0).map(isManageable) == true } : peers)
        } ?? .leftmost
      enqueuePlacement(key, visiblePlacement: placement, automatic: true)
    }
  }

  // The shared copy may disappear before the next poll. Record this
  // primary in the veto without making it a drag target.
  private func observeSettledReturn(_ key: String, item: ClassifiedSourceItem?, boundary: ItemFrame?) {
    guard let boundary, let windows = lastCompleteStatusWindows else { return }
    settledReturns[key]?.observe(item, boundary: boundary, windows: windows, complete: scanComplete)
  }

  private func stopWaitingForReturn(_ key: String, repair: HiddenSourceRepair) {
    // A leftmost insertion depends on all earlier returns landing. Leave
    // dependent items available for Retry even across a later AX gap.
    for (other, pending) in hiddenSourceRepairs {
      if other != key {
        guard let order = repair.clippedReturnOrder,
          let index = pending.clippedReturnOrder, index >= order else { continue }
      }
      settledReturns[other] = pending.returnWindow
      hiddenSourceRepairs.removeValue(forKey: other)
    }
  }

  /// A manual reorder supersedes the order observed before expansion.
  /// Only a leading group can still be restored with leftmost insertions.
  static func reorderInterruptedReturns(_ keys: [String], repairs: inout [String: HiddenSourceRepair]) {
    let leading = keys.prefix { repairs[$0]?.clippedReturnOrder != nil }
    for key in keys.dropFirst(leading.count) where repairs[key]?.clippedReturnOrder != nil {
      repairs.removeValue(forKey: key)
    }
    for (index, key) in leading.reversed().enumerated() {
      repairs[key]?.clippedReturnOrder = index
    }
  }

  private func resetUnsafeScans() {
    unsafeScans = 0
    rowUnavailableSince = nil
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

  func validateConcealment(hidden: Set<String>? = nil, now: ContinuousClock.Instant = .now,
    using side: (ClassifiedSourceItem) -> Bool?) {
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
    // Lifecycle notifications can deliver several polls during one row
    // animation. When the entire row loses its boundary, require a later
    // sample before revealing. A known misplaced item still takes priority.
    if misplaced.isEmpty, unsafe.count == items.count {
      if unsafeScans == 0 { rowUnavailableSince = now }
      if let since = rowUnavailableSince, now - since < .milliseconds(500) {
        scanComplete = false
        unsafeScans = 1
        return
      }
    } else {
      rowUnavailableSince = nil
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
    if !usable { pendingHiddenReturns.removeAll() }
    if readiness != .complete {
      invalidateRecoveryObservation()
      rankedDisplayCandidate = nil
    }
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

  struct ReturnWindow {
    let pid: Int32
    private(set) var ids: Set<UInt32>

    // Keep only enough evidence to recognise the competing AX binding.
    // The operation always takes its source from the current inventory.
    struct BlockedReturn {
      let pid: Int32
      let id: UInt32
      let identifier: String?
      var deadline: Date?
    }
    var blocked: BlockedReturn?

    mutating func trackReplacement(_ offscreen: ClassifiedSourceItem?, returning: Bool, now: Date) {
      guard let item = offscreen, !matches(item), let id = item.observation.statusWindowIdentifier, id > 0 else {
        blocked = nil
        return
      }
      let source = item.observation
      if blocked?.pid == source.processIdentifier, blocked?.id == id {
        // Changing the identifier back cannot revive an earlier request.
        if blocked?.identifier != source.metadata.identifierCandidate { blocked?.deadline = nil }
      } else {
        blocked = returning ? BlockedReturn(pid: source.processIdentifier, id: id,
          identifier: source.metadata.identifierCandidate, deadline: now.addingTimeInterval(7)) : nil
      }
    }

    init?(_ source: ClassifiedSourceItem, mirrors: Set<UInt32> = []) {
      let observation = source.observation
      guard let id = observation.statusWindowIdentifier, id > 0, observation.processIdentifier > 0 else { return nil }
      self.pid = observation.processIdentifier
      self.ids = mirrors.union([id])
    }

    // Keep the entire group through an AX gap while any known copy
    // survives. Retire individual IDs only with a bound primary. New
    // measurements can extend the veto, never grant permission to move.
    @MainActor mutating func observe(_ item: ClassifiedSourceItem?, boundary: ItemFrame,
      windows: [StatusWindowState], complete: Bool) {
      if complete && !isPresent(in: windows) {
        ids.removeAll()
        return
      }
      guard let item, item.observation.processIdentifier == pid,
        let id = item.observation.statusWindowIdentifier, id > 0 else { return }
      let copies = measuredCopies(of: item, boundary: boundary, windows: windows)
      // AX may switch to a previously unseen primary. Only a measured
      // copy shared with the settled group links that window to this wait.
      guard matches(item, mirrors: copies) else { return }
      ids.insert(id)
      ids.formUnion(copies)
      if complete {
        let owner = pid
        ids.formIntersection(windows.lazy.filter { $0.processIdentifier == owner }.map(\.windowIdentifier))
      }
    }

    @MainActor private func measuredCopies(of item: ClassifiedSourceItem, boundary: ItemFrame,
      windows: [StatusWindowState]) -> Set<UInt32> {
      let source = item.observation
      if source.isOnscreen == false {
        return AppModel.returnMirrorIDs(item, boundary: boundary, windows: windows)
      }
      guard source.isOnscreen == true, source.role == "AXMenuBarItem", item.manageability.status != .protected,
        let bundle = source.bundleIdentifier, item.identity.persistentKey == bundle, !bundle.hasPrefix("com.apple."),
        let frame = source.frame, frame.isUsable, let id = source.statusWindowIdentifier,
        Set(windows.map(\.windowIdentifier)).count == windows.count,
        let primary = windows.first(where: { $0.windowIdentifier == id }), primary.processIdentifier == pid,
        primary.isOnscreen, let row = primary.menuBarRow, row.isUsable, row.contains(primary.frame),
        primary.frame.contains(frame), primary.frame.height == row.height,
        NativeMenuBarController.hiddenSide(primary.frame, boundary: boundary) == false,
        row.minX < boundary.maxX, boundary.maxX <= row.maxX else { return [] }
      return Set(windows.compactMap { copy in
        NativeMenuBarController.isMeasuredMirror(copy, of: primary, boundary: boundary) ? copy.windowIdentifier : nil
      })
    }

    // A protected timeout can omit the settled window for one scan.
    // Cancel a provisional return if that window reappears, even when
    // AX still reports the rival. Leave interrupted insertions intact.
    @MainActor func blocksNewReturn(in windows: [StatusWindowState], pending: inout HiddenSourceRepair?) -> Bool {
      guard isPresent(in: windows) else { return false }
      if let repair = pending, !repair.toHidden, repair.clippedReturnOrder == nil {
        pending = nil
      }
      return true
    }

    func isPresent(in windows: [StatusWindowState]) -> Bool {
      windows.contains { $0.processIdentifier == pid && ids.contains($0.windowIdentifier) }
    }

    func matches(_ item: ClassifiedSourceItem, mirrors: Set<UInt32> = []) -> Bool {
      guard item.observation.processIdentifier == pid, let id = item.observation.statusWindowIdentifier,
        id > 0 else { return false }
      return ids.contains(id) || !ids.isDisjoint(with: mirrors)
    }
  }

  @MainActor struct HiddenSourceRepair {
    var source: ClassifiedSourceItem {
      didSet {
        if !matches(oldValue) { lastAttempt = nil }
        if source.observation.processIdentifier != oldValue.observation.processIdentifier { returnWindowIDs.removeAll() }
      }
    }
    var toHidden = true
    var replacesLanding = false
    var clippedReturnOrder: Int?
    var reorderedKeys = Set<String>()
    var awaitingVisibilityUntil: Date?
    private(set) var hadAXGap = false
    private(set) var attempts = 0
    enum Attempt { case unverified, interrupted }
    private(set) var lastAttempt: Attempt?
    private(set) var notBefore = Date.distantPast

    // AX can follow a different display while another copy is still visible.
    // Remember the primary and measured copies even when they go offscreen.
    // Continuity only vetoes a restart. It never supplies a drag target.
    private(set) var returnWindowIDs = Set<UInt32>()

    mutating func observeReturnWindows(mirrors: Set<UInt32>, in windows: [StatusWindowState]?) {
      guard !toHidden, let windows, let binding = ReturnWindow(source, mirrors: mirrors) else { return }
      returnWindowIDs.formUnion(binding.ids)
      returnWindowIDs.formIntersection(windows.lazy.filter { $0.processIdentifier == binding.pid }.map(\.windowIdentifier))
    }

    var returnWindow: ReturnWindow? {
      toHidden ? nil : ReturnWindow(source, mirrors: returnWindowIDs)
    }

    // A menu or earlier insertion can delay the move after a mirror clears.
    // A posted drag spends that wait. Cancellation before posting refunds
    // the attempt, so the same deadline still applies even on a retry.
    private var deferredReturnDeadline: Date? {
      !toHidden && attempts == attemptsAtVerification ? verifiedVisibilityDeadline : nil
    }

    // An uninterrupted binding has already met the deadline. A gap or
    // another measured copy must settle within the original seven seconds.
    mutating func resumeDeferredReturn(for item: ClassifiedSourceItem?, boundary: ItemFrame?,
      windows: [StatusWindowState]?) -> Bool {
      guard awaitingVisibilityUntil == nil, let deadline = deferredReturnDeadline else { return false }
      if let item, matches(item), AppModel.returnMirrorIDs(item, boundary: boundary, windows: windows).isEmpty {
        return false
      }
      awaitingVisibilityUntil = deadline
      return true
    }

    var waitingWindow: ReturnWindow? {
      awaitingVisibilityUntil == nil && deferredReturnDeadline == nil ? nil : returnWindow
    }

    // Interrupted returns own a slot. An ordinary recreation can keep
    // its original deadline only through the same process and a known
    // window. Neither case authorizes a move across a visible copy.
    func retainsReturn(for item: ClassifiedSourceItem, mirrors: Set<UInt32>) -> Bool {
      clippedReturnOrder != nil || waitingWindow?.matches(item, mirrors: mirrors) == true
    }

    func waitingForOtherProcess(than item: ClassifiedSourceItem) -> Bool {
      clippedReturnOrder != nil && waitingWindow != nil
        && source.observation.processIdentifier != item.observation.processIdentifier
    }

    // Only the slot, attempt count and cooldown belong to the insertion.
    // The mirror deadline belongs to the old process, even if the new one
    // reuses its window number. Never switch while a known copy survives.
    mutating func replaceWaitingOwner(with item: ClassifiedSourceItem, boundary: ItemFrame?,
      windows: [StatusWindowState]?) -> Bool {
      guard waitingForOtherProcess(than: item), item.identity.persistentKey == source.identity.persistentKey,
        let windows, let waitingWindow,
        !waitingWindow.isPresent(in: windows),
        NativeMenuBarController.isOffscreenReturn(item, boundary: boundary, windows: windows)
          || !AppModel.returnMirrorIDs(item, boundary: boundary, windows: windows).isEmpty else { return false }
      source = item
      awaitingVisibilityUntil = nil
      verifiedVisibilityDeadline = nil
      return true
    }

    func blocksRebinding(to item: ClassifiedSourceItem, mirrors: Set<UInt32> = []) -> Bool {
      guard waitingWindow?.matches(item, mirrors: mirrors) == true else { return false }
      return source.observation.statusWindowIdentifier == item.observation.statusWindowIdentifier
        || !NativeMenuBarController.preservesSourceIdentity(original: source, current: item)
    }

    // A verified replacement shares the slot's limit, never the result
    // of an attempt on a different native window.
    var needsSafetyReveal: Bool { exhausted && lastAttempt == .unverified }

    func skipping(order: Int, predecessors: Set<String>, prior: ClippedSlot?) -> ClippedSlot {
      var slot = prior ?? ClippedSlot(order: order, predecessors: predecessors)
      slot.attempts = attempts
      slot.notBefore = notBefore
      return slot
    }

    static func returning(_ item: ClassifiedSourceItem, slot: ClippedSlot?) -> Self {
      var repair = Self(source: item, toHidden: false, clippedReturnOrder: slot?.order)
      if let slot {
        repair.attempts = slot.attempts
        repair.notBefore = slot.notBefore
      }
      return repair
    }

    func matches(_ current: ClassifiedSourceItem) -> Bool {
      NativeMenuBarController.preservesSourceIdentity(original: source, current: current)
        && source.observation.statusWindowIdentifier == current.observation.statusWindowIdentifier
    }

    // Match the native window even when AX has no item. A second window
    // or a conflicting observation cannot establish singleton continuity.
    private static func singleWindow(for source: ClassifiedSourceItem, in observed: [ClassifiedSourceItem],
      windows: [StatusWindowState]?) -> (window: StatusWindowState, item: ClassifiedSourceItem?)? {
      let pid = source.observation.processIdentifier
      guard pid > 0, let id = source.observation.statusWindowIdentifier, id > 0, let windows,
        let bundle = source.observation.bundleIdentifier else { return nil }
      let matches = windows.filter { $0.processIdentifier == pid || $0.windowIdentifier == id }
      guard matches.count == 1, let window = matches.first, window.frame.isUsable,
        window.windowIdentifier == id, window.processIdentifier == pid else { return nil }
      let peers = observed.filter { $0.observation.processIdentifier == pid
        || $0.observation.bundleIdentifier == bundle || $0.observation.statusWindowIdentifier == id }
      guard peers.count <= 1 else { return nil }
      if let item = peers.first?.observation {
        guard item.processIdentifier == pid, item.bundleIdentifier == bundle, item.statusWindowIdentifier == id,
          item.isOnscreen == window.isOnscreen, let frame = item.frame, frame.isUsable,
          window.frame.contains(frame) else { return nil }
      }
      return (window, peers.first)
    }

    static func hasSingleBinding(_ item: ClassifiedSourceItem, in observed: [ClassifiedSourceItem],
      windows: [StatusWindowState]?) -> Bool {
      singleWindow(for: item, in: observed, windows: windows)?.item == item
    }

    // A menu can delay the first drag after visibility is confirmed.
    // Keep the original deadline for recovering AX during that delay.
    // An uninterrupted binding has already met the visibility deadline.
    private(set) var verifiedVisibilityDeadline: Date?
    private(set) var attemptsAtVerification = 0

    mutating func confirmVisibility() {
      attemptsAtVerification = attempts
      verifiedVisibilityDeadline = awaitingVisibilityUntil
      awaitingVisibilityUntil = nil
    }

    // A window or protected placeholder can preserve the deadline, never
    // start a wait or release a move. Recheck the binding when AX returns.
    func waitingWithoutAX(in observed: [ClassifiedSourceItem], windows: [StatusWindowState]?, now: Date) -> Self? {
      guard toHidden, let deadline = awaitingVisibilityUntil ?? verifiedVisibilityDeadline, now < deadline, attempts == 0,
        let key = source.identity.persistentKey, key == source.observation.bundleIdentifier,
        source.observation.role == "AXMenuBarItem", source.observation.isOnscreen == false || verifiedVisibilityDeadline != nil,
        source.manageability.status != .protected,
        let match = Self.singleWindow(for: source, in: observed, windows: windows) else { return nil }
      if match.window.isOnscreen {
        guard match.item?.observation.role == "UnverifiedStatusWindow" else { return nil }
      } else if match.item != nil || verifiedVisibilityDeadline != nil {
        // A previously visible window may already have returned behind the divider.
        return nil
      }
      var waiting = self
      waiting.awaitingVisibilityUntil = deadline
      waiting.hadAXGap = true
      return waiting
    }

    // A previous move in the batch can outlive the poll that queued us.
    // A new AX gap must be handled before the native controller treats it
    // as a refusal. Never carry a singleton across a second window.
    func acceptsDragInventory(_ observed: [ClassifiedSourceItem], windows: [StatusWindowState]?) -> Bool {
      guard replacesLanding || (toHidden && verifiedVisibilityDeadline != nil),
        let key = source.identity.persistentKey, key == source.observation.bundleIdentifier else { return true }
      guard let item = observed.first(where: { $0.identity.persistentKey == key }),
        item.manageability.status != .protected, matches(item) else { return false }
      return !(hadAXGap || replacesLanding) || Self.hasSingleBinding(item, in: observed, windows: windows)
    }

    func interruptedBeforeDrag(in observed: [ClassifiedSourceItem], windows: [StatusWindowState]?,
      now: Date) -> Self? {
      var pending = self
      pending.deferTransientFailure(dragStarted: false)
      return pending.waitingWithoutAX(in: observed, windows: windows, now: now)
    }

    mutating func takeAttempt(now: Date) -> Bool {
      // A refused source stays in its mismatch/Retry state instead of causing endless native input.
      guard canAttempt(now: now) else { return false }
      attempts += 1
      lastAttempt = .unverified
      notBefore = now.addingTimeInterval(3)
      return true
    }

    var exhausted: Bool { attempts >= 3 }
    func canAttempt(now: Date) -> Bool { awaitingVisibilityUntil == nil && !exhausted && now >= notBefore }

    // A posted drag can settle after cleanup. Count it even if the relay
    // reports a transient failure. On the last interruption a still-bound
    // offscreen return remains available for Retry without a full reveal.
    mutating func deferTransientFailure(dragStarted: Bool) {
      lastAttempt = dragStarted ? .interrupted : nil
      if !dragStarted { attempts = max(0, attempts - 1) }
    }

    mutating func cancelAttempt(for item: ClassifiedSourceItem, displayChanged: Bool, dragStarted: Bool) {
      guard (displayChanged || dragStarted), matches(item) else { return }
      deferTransientFailure(dragStarted: dragStarted)
    }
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
      let suspended = recovery.interrupted(concealed: concealed || native.isConcealed,
        hasHidden: !layout.hiddenKeys.isEmpty, suspending: true,
        placementInProgress: placementOperationRunning && operationTask?.isCancelled == false)
      cancelScan()
      reveal(cause: .environmentChange)
      transition(to: suspended)
      scanComplete = false
      diagnosticHistory.record(.lifecycle, outcome: .suspended)
      modelLog.notice("session suspended: \(reason, privacy: .public); waiting for wake and active session")
      return
    }
    if wasSuspended {
      renewDropdownSelections()
      revalidateDisplayInventory()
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
    guard recovery != .paused, recovery != .temporary else { return }
    modelLog.notice("environment changed: \(reason, privacy: .public); revealing, re-applying in 10 s")
    reveal(cause: .environmentChange)
    message = L("Display or session changed. Items are revealed; the saved layout is applied again shortly.")
    if layout.items.contains(where: { $0.placement != .menuBar }) {
      transition(to: .waiting(Date().addingTimeInterval(10), .environmentChange))
    }
  }

  private func revalidateDisplayInventory(rowChangedDuringScan: Bool = false) {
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
    if !recoveryRequired {
      transition(to: recovery.interrupted(concealed: concealed, hasHidden: !layout.hiddenKeys.isEmpty,
        suspending: false))
    }
    if concealed { message = NativeMenuActionError.inventoryUnavailable.localizedDescription }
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
    guard let reservation = recovery.reservation(at: now), canApplyLayout, !concealed else { return false }
    guard deferredPlacements.requests.isEmpty else { return false }
    guard !dropdownShown, inputIsIdle() else {
      scheduleRecovery(after: 0.25)
      return false
    }
    transition(to: reservation)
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
    if shouldRecover {
      let reason: DiagnosticHistory.Reason
      switch cause {
      case .geometryUnavailable: reason = .geometryUnavailable
      case .identityChanged: reason = .identityChanged
      case .inventoryUnavailable(.permissionDenied, _, _, _): reason = .permissionDenied
      default: reason = .inventoryUnavailable
      }
      transition(to: .waiting(Date().addingTimeInterval(reason == .geometryUnavailable ? 3 : 0), reason))
    }
  }

  func reveal(keepingVisible: Bool = false) {
    renewDropdownSelections()
    reveal(cause: .userReveal)
    if keepingVisible { transition(to: .paused) }
  }

  private func reveal(cause: RevealCause, affectedBundles: [String] = [], cancelLaunchRestore: Bool = true) {
    let reason = recordConcealmentReveal(cause, affectedBundles: affectedBundles)
    recordReveal(reason, affectedBundles: affectedBundles)
    if cancelLaunchRestore {
      switch cause {
      case .identityReview: transition(to: .review(.identityReview))
      case .operationFailure: transition(to: .review(.operationFailure))
      case .userReveal: transition(to: .temporary)
      default: break
      }
    }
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
      recovery.resumesOnOpen, !layout.hiddenKeys.isEmpty else { return }
    guard canApplyLayout else {
      if recovery == .temporary, layoutReadiness == .unavailable, permissionGranted,
        !busy, !observingMenu, !recoveryRequired, !waitingForDisplayInventory, !sessionSuspended {
        transition(to: .waiting(Date(), .inventoryUnavailable))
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
        transition(to: .review(.identityReview))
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
      mirrorRefresh.invalidate(key)
      updateVisibleMirrors(visibleMirrors)
      refresh(showProgress: false)
      return
    }
    let menuBar = layout.items.filter { $0.placement == .menuBar }
    var visiblePlacement: NativeMenuBarController.VisiblePlacement = .leftmost
    if let index = menuBar.firstIndex(where: { $0.id == key }), index > 0 {
      let next = menuBar.dropFirst(index + 1).compactMap { liveItem($0.id) }
        .first { native.isVerifiedVisible($0) }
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

  private struct HiddenReturnInterrupted: Error {
    let snapshot: InventorySnapshot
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
    if !attemptedLaunchRestore { transition(to: .idle) }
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
              let dragRevision = self.native.targetedDragRevision
              let moved: ClassifiedSourceItem
              do {
                if toHidden {
                  let repair = automatic.contains(saved.id) ? self.hiddenSourceRepairs[saved.id] : nil
                  moved = try await self.native.hideWhileConcealed(item, requireSingleWindow: repair?.hadAXGap == true) {
                    if repair?.acceptsDragInventory($0.items, windows: $0.statusWindows) == false {
                      throw HiddenReturnInterrupted(snapshot: $0)
                    }
                  }
                } else {
                  // Retry can supersede an automatic move while its replacement
                  // is still ambiguous. It needs the same proof before pressing.
                  let repair = self.hiddenSourceRepairs[saved.id]
                  moved = try await self.native.showWhileConcealed(item, placement: visiblePlacements[saved.id] ?? .leftmost,
                    returningMenuBarItem: automatic.contains(saved.id) || self.offscreenMenuBarKeys.contains(saved.id),
                    requireSingleWindow: repair?.replacesLanding == true) {
                    if let repair, repair.replacesLanding,
                      !repair.acceptsDragInventory($0.items, windows: $0.statusWindows) {
                      throw NativeMenuActionError.inventoryUnavailable
                    }
                  }
                }
              } catch let interruption as HiddenReturnInterrupted {
                let snapshot = interruption.snapshot
                self.hiddenSourceRepairs[saved.id] = self.hiddenSourceRepairs[saved.id]?.interruptedBeforeDrag(
                  in: snapshot.items, windows: snapshot.statusWindows, now: Date())
                failedSource = nil
                return false
              } catch is CancellationError {
                if automatic.contains(saved.id) {
                  self.hiddenSourceRepairs[saved.id]?.cancelAttempt(for: item,
                    displayChanged: self.operationDisplayRevision != self.displayChangeRevision,
                    dragStarted: dragRevision != self.native.targetedDragRevision)
                }
                throw CancellationError()
              } catch let error as NativeMenuActionError {
                self.recordOperationFailure(error, context: "placement",
                  affectedBundles: item.observation.bundleIdentifier.map { [$0] } ?? [])
                if automatic.contains(saved.id),
                  Self.deferAutomaticPlacementFailure(error, repair: &self.hiddenSourceRepairs[saved.id],
                    dragStarted: dragRevision != self.native.targetedDragRevision) {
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
            let attempt = self.beginLayoutAttempt(automatic: false)
            try await self.performLayoutAttempt(attempt) {
              try await self.applyAndConceal(menuBarMoves: .only(restoring), layout: requested)
            }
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

  static func deferAutomaticPlacementFailure(_ error: Error, repair: inout HiddenSourceRepair?,
    dragStarted: Bool) -> Bool {
    guard let error = error as? NativeMenuActionError,
      [.inputNotIdle, .inputInterrupted, .placementInterrupted, .inventoryUnavailable].contains(error),
      var pending = repair else { return false }
    pending.deferTransientFailure(dragStarted: dragStarted)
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
    let attempt = beginLayoutAttempt(automatic: recovering || launchRestoreRunning)
    message = L("Applying placements…")
    var failure: DiagnosticHistory.SavedLayoutFailure?
    runOperation(revealOnFailure: false, deactivateApp: !fromDropdown, keepDropdown: fromDropdown,
      diagnosticContext: "layout", savedLayoutFailure: { failure }) {
      try await self.performLayoutAttempt(attempt) {
        try await operation { failure = $0 }
      }
    }
  }

  private func beginLayoutAttempt(automatic: Bool) -> UUID {
    let attempt = UUID()
    transition(to: .applying(attempt, automatic: automatic, retry: automatic ? recovery.obstacleRetry : nil))
    return attempt
  }

  // Every full apply, including the fallback for an explicit placement,
  // settles here. A retry is always a new Resume without visible reordering.
  private func performLayoutAttempt(_ attempt: UUID, operation: () async throws -> Void) async throws {
    var failure: Error?
    defer {
      transition(to: recovery.finishing(attempt, error: failure, concealed: native.isConcealed,
        hasHidden: !layout.hiddenKeys.isEmpty, permission: permissionGranted, storageFailed: recoveryRequired))
    }
    do { try await operation() }
    catch {
      failure = error
      if case let .applying(current, _, _) = recovery, current == attempt,
        NativeMenuBarController.diagnosticReason(error) == .permissionDenied,
        !currentAccessibilityPermission() {
        acceptPermissionLoss(nil)
      }
      throw error
    }
  }

  // Busy operations cannot rely on the queued background poll. Replace a
  // superseded observation once, within the original scan budget, before
  // it can change saved identities or authorize another placement.
  func readOperationInventory(_ read: (ContinuousClock.Instant) async -> InventorySnapshot?) async throws
    -> InventorySnapshot {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    for _ in 0..<2 {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { break }
      operationScanChanges = []
      let result = await read(deadline)
      try Task.checkCancellation()
      guard result?.permission != .denied, currentAccessibilityPermission() else {
        acceptPermissionLoss(result)
        throw AppError.message(message ?? NativeMenuActionError.inventoryUnavailable.localizedDescription)
      }
      guard let snapshot = result, ContinuousClock.now < deadline else { break }
      guard let changes = operationScanChanges else { continue }
      if !changes.isEmpty {
        let sources = items + snapshot.items
        if sources.contains(where: { $0.observation.bundleIdentifier.map(changes.contains) ?? true })
          || layout.items.contains(where: { changes.contains(Self.bundle(ofKey: $0.id)) }) { continue }
      }
      return snapshot
    }
    scanComplete = false
    throw NativeMenuActionError.inventoryUnavailable
  }

  private func freshOperationInventory(preservingConcealment: Bool = false) async throws {
    let snapshot = try await readOperationInventory(inventoryService.operationScan)
    if preservingConcealment {
      guard snapshot.layoutReadiness != .unavailable,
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
    let layout = requested ?? self.layout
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
        // Final concealment rebinds clipped Menu Bar items. An offscreen
        // hidden source has no visible drag target, even outside the desktop.
        if clipped || (hidden && item.observation.isOnscreen == false) { return false }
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
          restoringClipped: plan.restoringClipped, previousItems: self.items,
          onInterruptedReturns: self.rememberInterruptedReturns,
          readSourceStatusWindows: self.inventoryService.readSources)
        if self.recoveringLayout {
          for (key, repair) in self.pendingHiddenReturns where hidden.contains(key) {
            self.hiddenSourceRepairs[key] = repair
          }
        }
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
    let windowsBeforePreparation = lastCompleteStatusWindows
    do {
      canFollowActiveRow = true
      defer { canFollowActiveRow = false }
      return try await prepare(item) { snapshot in
        try NativeMenuBarController.validateProxySelection(item, in: snapshot)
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
      try NativeMenuBarController.validateProxySelection(item, in: snapshot,
        beforeRowChange: windowsBeforePreparation)
      try verify(snapshot)
      modelLog.notice("verified new active menu-bar row before promotion")
    }
  }

  func activate(_ selection: DropdownSelection, secondary: Bool = false) {
    guard canActivate(selection) else { return }
    renewDropdownSelections()
    let item = selection.item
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
    do { try await native.restoreActivation(beforeNextActivation: !automatically) }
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
    // A newer operation supersedes an order still waiting for a complete poll.
    pendingMenuBarOrder = nil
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
    let wasActive = NSApp.isActive
    // Closing the popover can synchronously trigger Stop or a session
    // change. Register the task before either callback can cancel it.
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
            if launchRestoreRunning && !awaitingLayoutRecovery { modelLog.notice("settings: launch restore failed"); showSettings?() }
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
    if !keepDropdown { closeDropdown?() }
    if deactivateApp { NSApp.deactivate() }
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
    // Undo and Redo remain available while an unrelated owner times out.
    if usingProtectedTimeouts, canApplyLayout, concealed { return }
    pendingMenuBarOrder = nil
    guard canEdit else { return }
    if !attemptedLaunchRestore { transition(to: .idle) }
    message = nil
    runOperation(revealOnFailure: false, deactivateApp: false, diagnosticContext: "menuBarOrder") {
      if self.native.hasPendingActivation { try await self.native.restoreActivation() }
      try await self.synchronizeMenuBarOrder(ordered)
    }
  }

  private func resumeMenuBarOrder(after inspection: NativeMenuBarController.Inspection) {
    guard let ordered = pendingMenuBarOrder else { return }
    let keys = ordered.compactMap(\.identity.persistentKey)
    let scope = Set(keys)
    let current = menuBarItems(in: layout, limitedTo: scope)
    // Never add a timed-out owner to Undo or transfer it to a new window.
    guard concealed, unsafeScans == 0, scope.count == ordered.count, current.count == ordered.count,
      zip(ordered, current).allSatisfy({ original, item in
        let request = PlacementBacklog.Request(source: original, destination: .menuBar, interruptions: 0)
        return request.matches(item, destination: .menuBar)
          && inspection.items[item.observation.runtimeID]?.isVerifiedVisible == true
      }) else {
      pendingMenuBarOrder = nil
      message = L("Previous layout saved. Choose Apply Saved Layout when editing resumes.")
      return
    }
    applyPendingMenuBarOrder()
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
    if case .obstructed = recovery { transition(to: .review(.unsafeConcealment)) }
    if next.hiddenKeys.isEmpty && reapplyNotBefore != nil { transition(to: .idle) }
    for key in settledReturns.keys where next.items.first(where: { $0.id == key })?.placement != .menuBar {
      settledReturns[key]?.blocked = nil
    }
    for (key, request) in deferredPlacements.requests
      where next.items.first(where: { $0.id == key })?.placement != request.destination {
      deferredPlacements.remove(key)
    }
    for key in previous.hiddenKeys.symmetricDifference(next.hiddenKeys) {
      hiddenSourceRepairs.removeValue(forKey: key)
      offscreenMenuBarKeys.remove(key)
      mirrorRefresh.invalidate(key)
      if visibleMirrorKeys.contains(key) { visibleMirrors = visibleMirrors.filter { $0.bundle != key } }
    }
    layout = next
    guard persist() else { return false }
    let priorSlots = skippedReturns
    if !skippedReturns.isEmpty {
      let menuBar = next.items.filter { $0.placement == .menuBar }
      let remaining = Set(menuBar.map(\.id))
      Self.retireSlots(Set(skippedReturns.keys).subtracting(remaining),
        repairs: &hiddenSourceRepairs, slots: &skippedReturns)
      if applyingMenuBarOrder, menuBar != previous.items.filter({ $0.placement == .menuBar }) {
        // A reorder (including Undo) preserves offline slots. Change where
        // a late return will land without adding it to the native reorder.
        let eligible = Set(menuBar.filter { canChoosePlacement(for: $0) }.map(\.id))
        var predecessors = Set<String>()
        for item in menuBar {
          skippedReturns[item.id]?.predecessors = predecessors
          skippedReturns[item.id]?.reorderedKeys = eligible
          if eligible.contains(item.id) { predecessors.insert(item.id) }
        }
      } else {
        // A forgotten key can be discovered again as a new Menu Bar item.
        for key in skippedReturns.keys {
          skippedReturns[key]?.predecessors.formIntersection(remaining)
          skippedReturns[key]?.reorderedKeys.formIntersection(remaining)
        }
      }
    }
    savedMenuBarKeys.formUnion(previous.hiddenKeys)
    savedMenuBarKeys.formIntersection(next.items.filter { $0.placement == .menuBar }.map(\.id))
    if undoable {
      // Keep the original scope through successive Undo/Redo registrations.
      let orderKeys = originalKeys ?? Set(items.filter { isManageable($0) }.compactMap(\.identity.persistentKey))
      let revision = concealmentRevision
      let removedSlots = priorSlots.filter { skippedReturns[$0.key] == nil }.map { key, slot in
        let successors = priorSlots.compactMap { $1.predecessors.contains(key) ? $0 : nil }
        return (key, slot, successors)
      }
      let removedPeers = priorSlots.compactMap { key, slot -> (String, Set<String>, Set<String>)? in
        guard !applyingMenuBarOrder, let remaining = skippedReturns[key] else { return nil }
        let removed = slot.reorderedKeys.subtracting(remaining.reorderedKeys)
        guard !removed.isEmpty else { return nil }
        return (key, removed, slot.predecessors.intersection(removed))
      }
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
          // Undo of Forget or a lane change can restore an offline slot,
          // including its position relative to other still-absent owners.
          // Never revive a native request or carry a slot across a reveal.
          if target.concealed, target.concealmentRevision == revision {
            for (key, slot, successors) in removedSlots where target.liveItem(key) == nil
              && restored.items.contains(SavedItem(id: key)) {
              target.skippedReturns[key] = slot
              for peer in successors { target.skippedReturns[peer]?.predecessors.insert(key) }
            }
            // An ordinary peer may have had no slot of its own. Only an
            // explicit Undo restores its membership in the earlier edit.
            for (key, removed, predecessors) in removedPeers {
              target.skippedReturns[key]?.reorderedKeys.formUnion(removed)
              target.skippedReturns[key]?.predecessors.formUnion(predecessors)
            }
          }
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
      let keys = ordered.compactMap(\.identity.persistentKey)
      if ordered.count > 1, keys != prior.compactMap(\.identity.persistentKey) {
        // Undo can have a narrower scope than the interrupted sequence.
        // Keep its other slots in place without adding native move targets.
        let scope = Set(keys)
        let returnOrder = next.items.compactMap { item -> String? in
          // A skipped slot has its own destination and can follow a visible
          // neighbour. Only the remaining leftmost insertions need pruning.
          guard skippedReturns[item.id] == nil else { return nil }
          return scope.contains(item.id) || hiddenSourceRepairs[item.id]?.clippedReturnOrder != nil ? item.id : nil
        }
        Self.reorderInterruptedReturns(returnOrder, repairs: &hiddenSourceRepairs)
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
    if case .obstructed = recovery { invalidateRecoveryObservation() }
    if busy {
      if let bundles { operationScanChanges?.formUnion(bundles) }
      else { operationScanChanges = nil }
    }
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
      recoveryStatus: recovery.status, reapplyNotBefore: reapplyNotBefore, recoveringLayout: recoveringLayout, busy: busy, scanning: scanning,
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
    recovering.transition(to: .waiting(.distantPast, .inventoryUnavailable))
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
      recovering.transition(to: .waiting(.distantPast, .inventoryUnavailable))
      recovering.accept(InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
        items: IdentityAssessor().classify([hiddenSource, returnedSource]), warnings: [],
        metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 2)))
      guard recovering.layout.items.first(where: { $0.id == "example.bar" })?.placement == .menuBar,
        recovering.takeLayoutRecovery(now: .distantFuture, inputIsIdle: true) else {
        fputs("TRAYNOOK_NEW_ITEM_DROPPED_RECOVERY\n", stderr)
        return false
      }
    }

    // A superseded operation must not publish even a retry after Show All.
    for error in [NativeMenuActionError.inputNotIdle, .inputInterrupted, .inventoryUnavailable] {
      let attempt = recovering.beginLayoutAttempt(automatic: true)
      recovering.reveal()
      guard recovering.recovery.finishing(attempt, error: error, concealed: false,
        hasHidden: true, permission: true, storageFailed: false) == .temporary else { return false }
    }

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
