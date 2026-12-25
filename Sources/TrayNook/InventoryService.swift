import Foundation
import InventoryIdentityCore

/// Discovery and native operations have separate bounded queues. A blocked
/// background AX call cannot queue up work or hold up a user-initiated scan.
@MainActor
final class InventoryService {
  typealias Inspection = Result<NativeMenuBarController.Inspection, DiagnosticHistory.NativeInspectionFailure>
  private let polling: LatestRead<Void, InventorySnapshot>
  private let operations = LatestRead<Void, InventorySnapshot>(label: "TrayNook.LayoutInventory",
    timeout: .seconds(3), qos: .userInitiated) { _ in AccessibilityInventoryScanner().scan() }
  private let sources: LatestRead<Void, [StatusWindowState]>

  init(scanner: any InventoryScanning, sourceStatusSnapshot: @escaping @Sendable () -> [StatusWindowState]?) {
    polling = LatestRead(label: "TrayNook.Inventory", timeout: .seconds(3)) { _ in
      scanner.scan(promptForPermission: false)
    }
    sources = LatestRead(label: "TrayNook.SourceWindows", timeout: .seconds(1)) { _ in
      // Verify every source. Querying known IDs alone misses newly hidden items.
      sourceStatusSnapshot() ?? []
    }
  }

  func poll(until deadline: ContinuousClock.Instant? = nil) async -> InventorySnapshot? {
    await polling.read((), until: deadline)
  }
  func operationScan(until deadline: ContinuousClock.Instant) async -> InventorySnapshot? {
    await operations.read((), until: deadline)
  }
  func readSources() async -> [StatusWindowState]? { await sources.read(()) }
  func readSources(until deadline: ContinuousClock.Instant) async -> [StatusWindowState]? {
    await sources.read((), until: deadline)
  }

  func cancelSourceRead() { sources.cancelAll() }
  func cancelPoll() { polling.cancelAll(); sources.cancelAll() }
  func shutdown() { polling.shutdown(); sources.shutdown(); operations.shutdown() }

  /// A single Control Center visibility transition can coincide with a row relayout.
  /// Require the full targeted inspection to agree with the scanner before accepting it.
  static func inspect(isCurrent: () -> Bool, read: () async -> Inspection) async -> Inspection {
    let first = await read()
    guard case .failure(let failure) = first, failure.controlCenterVisibilityChanged,
      isCurrent() else { return first }
    do { try await Task.sleep(for: .milliseconds(80)) } catch { return first }
    guard isCurrent(), !Task.isCancelled else { return first }
    return await read()
  }
}

extension DiagnosticHistory.NativeInspectionFailure {
  var controlCenterVisibilityChanged: Bool {
    refusal == .visibilityChanged && bundleIdentifier == "com.apple.controlcenter"
  }
}
