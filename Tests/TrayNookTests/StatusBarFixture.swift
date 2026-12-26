import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

/// AppKit updates these preferences even when a test uses a memory-only layout.
@MainActor
struct StatusBarFixture {
  let launcher: NSStatusItem
  let native: NativeMenuBarController
  private let preferences: [(String, Any?)]

  static func requireAppClosed() throws {
    for id in ["io.github.mahenzon.TrayNook", "io.github.mahenzon.TrayNook.dev"] {
      try #require(Bundle.main.bundleIdentifier != id)
      try #require(NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty,
        "Run the check through Scripts/with-traynook-closed.swift to restore TrayNook Dev afterwards.")
    }
  }

  init(length: CGFloat = 0, metadataReader: WindowMetadataReader = WindowMetadataReader(),
    configure: (NSStatusItem) -> Void = { _ in }) {
    NSApplication.shared.setActivationPolicy(.accessory)
    preferences = ["TrayNookLauncher", "TrayNook.HiddenBoundary"].flatMap { name in
      ["Preferred Position", "Visible", "VisibleCC"].map { attribute in
        let key = "NSStatusItem \(attribute) \(name)"
        return (key, UserDefaults.standard.object(forKey: key))
      }
    }
    launcher = NSStatusBar.system.statusItem(withLength: length)
    if length == 0 { launcher.isVisible = false }
    configure(launcher)
    native = NativeMenuBarController(launcher: launcher, metadataReader: metadataReader)
  }

  func close(stopping model: AppModel? = nil) {
    if let model { model.stop() } else { native.remove() }
    NativeMenuBarController.removePreservingPosition(launcher)
    let defaults = UserDefaults.standard
    for (key, value) in preferences { defaults.set(value, forKey: key) }
    defaults.synchronize()
  }
}

@MainActor
func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
  let deadline = ContinuousClock.now.advanced(by: .seconds(2))
  while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
  try #require(condition(), "Timed out waiting for the expected state.", sourceLocation: sourceLocation)
}

final class HeldInventoryScanner: InventoryScanning, @unchecked Sendable {
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private var count = 0
  private var result: InventorySnapshot?

  var calls: Int { lock.withLock { count } }
  func set(_ snapshot: InventorySnapshot) { lock.withLock { result = snapshot } }
  func release(_ count: Int = 1) { for _ in 0..<count { gate.signal() } }

  func scan(promptForPermission: Bool) -> InventorySnapshot {
    lock.withLock { count += 1 }
    gate.wait()
    return lock.withLock { result } ?? InventorySnapshot(capturedAt: Date(), permission: .granted,
      completeness: .complete, items: [], warnings: [],
      metrics: ScanMetrics(durationMilliseconds: 0, inspectedApplicationCount: 0, sourceItemCount: 0))
  }
}

@MainActor
func scrollViews(in view: NSView) -> [NSScrollView] {
  let current = (view as? NSScrollView).map { [$0] } ?? []
  return current + view.subviews.flatMap { scrollViews(in: $0) }
}
