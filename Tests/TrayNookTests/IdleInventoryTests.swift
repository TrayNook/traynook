import AppKit
import Combine
import InventoryIdentityCore
import ServiceManagement
import Testing

@testable import TrayNook

@Suite("Idle inventory publications", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
@MainActor
struct IdleInventoryTests {
  @Test("Identical accepted inventories do not rebuild presentation", arguments: [false, true])
  func unchangedInventoryDoesNotPublish(includeBaseline: Bool) throws {
    let fixture = try IdleInventoryFixture()
    defer { fixture.close() }
    let model = fixture.model
    let baseline = includeBaseline ? ["example.baseline"] : []
    let snapshot = fixture.snapshot(bundles: baseline)
    model.accept(snapshot)
    #expect(model.scanComplete)
    #expect(model.items == snapshot.items)

    var publications = 0
    let subscription = model.objectWillChange.sink { publications += 1 }
    defer { subscription.cancel() }
    for _ in 0..<4 { model.accept(snapshot) }
    #expect(publications == 0,
      "An unchanged inventory must not invalidate Settings or Dropdown views while idle.")

    let changed = fixture.snapshot(bundles: baseline + ["example.arrived"])
    model.accept(changed)
    #expect(publications > 0, "A real inventory change must still update presentation.")
    #expect(model.items == changed.items)
    #expect(model.layout.items.contains { $0.id == "example.arrived" && $0.placement == .menuBar })

    publications = 0
    model.accept(changed)
    #expect(publications == 0)
  }

  @Test("A continuing denial is quiet until permission changes again")
  func repeatedDenial() throws {
    let fixture = try IdleInventoryFixture()
    defer { fixture.close() }
    let model = fixture.model
    let granted = fixture.snapshot(bundles: [])
    let denied = InventorySnapshot(capturedAt: Date(), permission: .denied, completeness: .incomplete,
      items: [], warnings: [], metrics: granted.metrics)
    var openings = 0
    model.showSettings = { openings += 1 }
    model.accept(denied)
    #expect(openings == 1)
    var publications = 0
    let subscription = model.objectWillChange.sink { publications += 1 }
    defer { subscription.cancel() }
    for _ in 0..<4 { model.accept(denied) }
    #expect(publications == 0)
    #expect(openings == 1)
    model.accept(granted)
    #expect(model.permissionGranted)
    model.accept(denied)
    #expect(!model.permissionGranted)
    #expect(openings == 2)
  }

  @Test("Quiet polls coalesce without progress publications, while manual refresh still shows progress")
  func quietPollScheduling() async throws {
    let scanner = HeldInventoryScanner()
    defer { scanner.release(4) }
    let fixture = try IdleInventoryFixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    // Measure idle publications only after AppKit has finished removing
    // the temporary status windows. A changing row is a real invalidation.
    try await model.native.waitForStableControls()
    model.accept(fixture.snapshot(bundles: []))

    var publications = 0
    let subscription = model.objectWillChange.sink { publications += 1 }
    defer { subscription.cancel() }
    model.refresh(showProgress: false)
    try await waitUntil { scanner.calls == 1 }
    model.refresh(showProgress: false)
    model.refresh()
    #expect(!model.scanning)
    #expect(scanner.calls == 1)
    #expect(publications == 0)

    scanner.release()
    try await waitUntil { fixture.permission.reads == 1 }
    #expect(!model.scanning)
    #expect(model.scanComplete && model.message == nil)
    #expect(publications == 0)

    model.refresh()
    #expect(model.scanning)
    #expect(publications == 1)
    try await waitUntil { scanner.calls == 2 }
    model.refresh()
    scanner.release()
    try await waitUntil { fixture.permission.reads == 2 }
    #expect(!model.scanning)
    #expect(model.scanComplete && model.message == nil)
    #expect(scanner.calls == 2)
    #expect(publications == 2)
  }

  @Test("A burst before discovery starts reads the newest inventory once", arguments: [false, true])
  func changesBeforeDiscovery(manualRequest: Bool) async throws {
    let scanner = HeldInventoryScanner()
    defer { scanner.release(2) }
    let fixture = try IdleInventoryFixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot(bundles: []))
    for _ in 0..<3 { model.runningApplicationsChanged(bundles: ["example.arrived"]) }
    if manualRequest { model.refresh(invalidateIcons: true) }
    let latest = fixture.snapshot(bundles: ["example.arrived"])
    scanner.set(latest)
    try await waitUntil { scanner.calls == 1 }
    #expect(model.scanning == manualRequest)
    scanner.release(2)
    try await waitUntil { model.items == latest.items && !model.scanning }
    #expect(scanner.calls == 1)
  }

  @Test("App changes during discovery share one fresh scan", arguments: [false, true])
  func appChangesQueueFreshScan(manualRequest: Bool) async throws {
    let scanner = HeldInventoryScanner()
    defer { scanner.release(4) }
    let fixture = try IdleInventoryFixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot(bundles: []))

    model.refresh(showProgress: false)
    try await waitUntil { scanner.calls == 1 }
    var publications = 0
    let subscription = model.objectWillChange.sink { publications += 1 }
    defer { subscription.cancel() }
    model.setRowCapacity(model.layout.rowCapacity)
    if manualRequest { model.refresh(invalidateIcons: true) }
    for _ in 0..<3 { model.runningApplicationsChanged(bundles: ["example.accessory"]) }
    #expect(publications == 0)
    #expect(!model.scanning)
    #expect(scanner.calls == 1)

    scanner.release()
    try await waitUntil { scanner.calls == 2 }
    #expect(fixture.permission.reads == 0, "The superseded scan should not reach inventory acceptance.")
    #expect(model.scanning == manualRequest)
    scanner.release()
    try await waitUntil { fixture.permission.reads == 1 && !model.scanning }
    #expect(scanner.calls == 2)
  }

  @Test("Unbundled helpers leave warm icons and quiet polling alone but cannot validate a stale read")
  func unbundledHelperChurn() async throws {
    let scanner = HeldInventoryScanner()
    defer { scanner.release(5) }
    let fixture = try IdleInventoryFixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    let snapshot = fixture.snapshot(bundles: ["example.baseline"])
    model.accept(snapshot)
    scanner.set(snapshot)
    _ = model.icon(for: "com.apple.controlcenter#clock")
    var publications = 0
    let subscription = model.objectWillChange.sink { publications += 1 }
    defer { subscription.cancel() }
    for pid in Int32(200)..<380 { model.runningApplicationsChanged(unbundledPIDs: [pid]) }
    #expect(publications == 0)
    #expect(scanner.calls == 0)

    // Losing an actual owner must start a scan even without its bundle ID.
    model.runningApplicationsChanged(unbundledPIDs: [100])
    try await waitUntil { scanner.calls == 1 }
    #expect(publications > 0)
    for _ in 0..<4 { model.runningApplicationsChanged(unbundledPIDs: [200]) }
    scanner.release()
    try await waitUntil { scanner.calls == 2 }
    #expect(fixture.permission.reads == 0)
    scanner.release()
    try await waitUntil { fixture.permission.reads == 1 }
    #expect(scanner.calls == 2)
  }

  @Test("Unrelated exits skip idle reads but cannot mask an arrival, an owner exit or an in-flight change")
  func unrelatedExits() async throws {
    let scanner = HeldInventoryScanner()
    defer { scanner.release(5) }
    let fixture = try IdleInventoryFixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    try await model.native.waitForStableControls()
    let initial = fixture.snapshot(bundles: ["example.baseline"])
    model.accept(initial)
    for _ in 0..<60 {
      model.runningApplicationsChanged(bundles: ["example.helper"], onlyRemovals: true)
    }
    // A real launch still needs immediate discovery, including a helper
    // which has just gained its first status item.
    let arrival = fixture.snapshot(bundles: ["example.baseline", "example.helper"])
    scanner.set(arrival)
    model.runningApplicationsChanged(bundles: ["example.helper"])
    try await waitUntil { scanner.calls == 1 }
    model.runningApplicationsChanged(bundles: ["example.unrelated"], onlyRemovals: true)
    scanner.release()
    try await waitUntil { scanner.calls == 2 }
    #expect(model.items == initial.items && fixture.permission.reads == 0)
    scanner.release()
    try await waitUntil { model.items == arrival.items }
    scanner.set(initial)
    model.runningApplicationsChanged(bundles: ["example.helper"], onlyRemovals: true)
    try await waitUntil { scanner.calls == 3 }
    scanner.release()
    try await waitUntil { model.items == initial.items }
    for _ in 0..<60 {
      model.runningApplicationsChanged(bundles: ["example.unrelated"], onlyRemovals: true)
    }
    model.refresh()
    #expect(model.scanning, "Unrelated exits must leave the scanner available for a manual refresh.")
    try await waitUntil { scanner.calls == 4 }
    scanner.release()
    try await waitUntil { !model.scanning }
    #expect(scanner.calls == 4)
  }

  @Test("Suspension discards queued lifecycle scans and resumes with one fresh scan")
  func suspensionDiscardsQueuedRefresh() async throws {
    let scanner = HeldInventoryScanner()
    defer { scanner.release(4) }
    let fixture = try IdleInventoryFixture(scanner: scanner)
    defer { fixture.close() }
    let model = fixture.model
    model.accept(fixture.snapshot(bundles: []))

    model.refresh(showProgress: false)
    try await waitUntil { scanner.calls == 1 }
    model.runningApplicationsChanged()
    model.environmentChanged(NSWorkspace.willSleepNotification.rawValue)
    model.runningApplicationsChanged()
    #expect(!model.scanComplete)

    scanner.release()
    model.environmentChanged(NSWorkspace.didWakeNotification.rawValue)
    try await waitUntil { scanner.calls == 2 }
    scanner.release()
    try await waitUntil { fixture.permission.reads == 1 && model.scanComplete }
    #expect(scanner.calls == 2)
  }
}

@MainActor
private final class IdleInventoryFixture {
  final class Permission { var reads = 0 }
  let permission = Permission()
  let model: AppModel
  private let controls: StatusBarFixture

  init(scanner: any InventoryScanning = AccessibilityInventoryScanner()) throws {
    try StatusBarFixture.requireAppClosed()
    controls = StatusBarFixture()
    let permission = permission
    model = AppModel(native: controls.native, store: nil,
      loginItemStatus: LoginItemStatus(read: { .notRegistered }, register: {}, unregister: {}),
      currentAccessibilityPermission: { permission.reads += 1; return true },
      inventoryScanner: scanner)
    controls.launcher.isVisible = false
  }

  func snapshot(bundles: [String]) -> InventorySnapshot {
    let items = IdentityAssessor().classify(bundles.enumerated().map { index, bundle in
      RawSourceItemObservation(runtimeID: "fixture:\(bundle)", processIdentifier: Int32(100 + index),
        bundleIdentifier: bundle, applicationName: bundle, role: "AXMenuBarItem",
        frame: ItemFrame(x: 1200 + Double(index) * 28, y: 6, width: 24, height: 24),
        actions: ["AXPress"], metadata: LiveAccessibilityMetadata(), observedOrder: index,
        isOnscreen: false)
    })
    return InventorySnapshot(capturedAt: Date(), permission: .granted, completeness: .complete,
      items: items, warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: items.count,
        sourceItemCount: items.count))
  }

  func close() {
    controls.close(stopping: model)
  }
}
