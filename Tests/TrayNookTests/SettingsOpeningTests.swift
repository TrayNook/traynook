import AppKit
import InventoryIdentityCore
import QuartzCore
import SwiftUI
import Testing

@testable import TrayNook

@Suite("Settings opening performance", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_SETTINGS_OPEN_BENCHMARK"] == "1"))
@MainActor
struct SettingsOpeningTests {
  // Run alone in an exclusive macOS GUI session, outside the sandbox, with TrayNook quit:
  // TRAYNOOK_SETTINGS_OPEN_BENCHMARK=1 Scripts/test.sh --filter SettingsOpeningTests
  // Measures content construction, excluding production frame restoration/activation; not display FPS.
  @Test("Measure first opening, retained content, and entry refresh")
  func settingsOpening() async throws {
    try StatusBarFixture.requireAppClosed()
    let controls = StatusBarFixture(length: 24)
    controls.launcher.isVisible = false
    defer { controls.close() }

    let (model, bundleCount) = try controls.settingsBenchmark(includeSystemApps: true)
    let inventory = model.items
    #expect(model.layout.items.count == 30)

    let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 760, height: 590),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let manageable = inventory.filter { model.isManageable($0) }.count
    print("SETTINGS_OPEN_FIXTURE savedItems=30 manageable=\(manageable) protected=\(30 - manageable) installedIconBundles=\(bundleCount) polling=false nativeControlsHidden=true")

    var phases: [String: Double] = [:]
    try await measure("firstRoot", window: window) {
      let creation = ContinuousClock.now
      let host = NSHostingView(rootView: SettingsView(model: model))
      phases["hostCreation"] = milliseconds(creation.duration(to: .now))
      let assignment = ContinuousClock.now
      window.contentView = host
      phases["contentAssignment"] = milliseconds(assignment.duration(to: .now))
      let presentation = ContinuousClock.now
      window.orderFront(nil)
      phases["orderFront"] = milliseconds(presentation.duration(to: .now))
    }
    for key in phases.keys.sorted() {
      print("SETTINGS_OPEN_PHASE case=firstRoot phase=\(key) duration=\(phases[key]!)ms")
    }

    window.orderOut(nil)
    try await Task.sleep(for: .milliseconds(100))
    try await measure("retainedOrderFront", window: window) { window.orderFront(nil) }

    window.orderOut(nil)
    try await Task.sleep(for: .milliseconds(100))
    try await measure("settingsEntryRefresh", window: window) {
      model.invalidateApplicationIcons()
      model.selectedTab = 0
      window.orderFront(nil)
    }

    window.orderOut(nil)
    window.contentView = nil
    try await Task.sleep(for: .milliseconds(100))
    try await measure("freshRootWarmIcons", window: window) {
      window.contentView = NSHostingView(rootView: SettingsView(model: model))
      window.orderFront(nil)
    }

    // Published scan/message changes can invalidate the whole Settings tree.
    // Exercise that separately from cold construction without starting native inspection.
    try await measure("scanMessageTransition", window: window, transition: {
      model.scanComplete = true
      model.scanning = false
      model.message = nil
    }) {
      model.scanComplete = false
      model.scanning = true
      model.message = "The menu bar is still being inspected. Keep editing after the scan completes."
    }
  }

  private func measure(_ name: String, window: NSWindow,
    transition: (() -> Void)? = nil, prepare: () -> Void) async throws {
    let heartbeat = HeartbeatMeasurements()
    let heartbeatTask = Task { @MainActor in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(2)) }
        catch { break }
        heartbeat.tick()
      }
    }
    defer { heartbeatTask.cancel() }
    let start = ContinuousClock.now
    prepare()
    let flushStart = ContinuousClock.now
    flush(window)
    let firstFlush = milliseconds(flushStart.duration(to: .now))
    let initial = milliseconds(start.duration(to: .now))
    // Captures construction even before the heartbeat task gets its first turn.
    heartbeat.tick()
    var work: [Double] = []
    var transitioned = false
    let deadline = start.advanced(by: .seconds(1))
    repeat {
      try await Task.sleep(for: .milliseconds(16))
      let frameStart = ContinuousClock.now
      if !transitioned, start.duration(to: .now) >= .milliseconds(250) {
        transition?()
        transitioned = true
      }
      flush(window)
      work.append(milliseconds(frameStart.duration(to: .now)))
    } while ContinuousClock.now < deadline
    heartbeatTask.cancel()
    await heartbeatTask.value
    let gaps = heartbeat.gaps.sorted()
    try #require(!work.isEmpty && !gaps.isEmpty)
    print("SETTINGS_OPEN case=\(name) initial=\(initial)ms firstFlush=\(firstFlush)ms settleWorkMax=\(work.max()!)ms heartbeatP95=\(gaps[Int(Double(gaps.count - 1) * 0.95)])ms heartbeatMax=\(gaps.last!)ms samples=\(gaps.count) elapsed=\(milliseconds(start.duration(to: .now)))ms")
    #expect(([initial, firstFlush] + work + gaps).allSatisfy { $0.isFinite && $0 >= 0 })
    // A hang guard; this is not a display-frame or full production opening budget.
    #expect(gaps.last! < 500, "Settings content blocked the main actor for over 500 ms.")
  }

  private func flush(_ window: NSWindow) {
    window.contentView?.layoutSubtreeIfNeeded()
    window.contentView?.displayIfNeeded()
    window.displayIfNeeded()
    CATransaction.flush()
  }
}
