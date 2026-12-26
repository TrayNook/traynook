import Foundation
import Testing

@testable import InventoryIdentityCore

@Suite("Gate A addition validation runner")
struct AdditionValidationRunnerTests {
  private let original = TestInventory.item("example.original")
  private let addition = TestInventory.item("example.target", pid: 200)

  @Test("Denied and incomplete baselines never arm validation")
  func invalidBaselinesDoNotArm() {
    for permission in [AccessibilityPermissionStatus.denied, .granted] {
      var armed = false
      let report = run([TestInventory.snapshot(permission: permission, complete: false)], marker: nil) { armed = true }
      #expect(!armed)
      #expect(report.status == (permission == .denied ? .accessibilityDenied : .inventoryIncomplete))
      #expect(report.completeScanCount == 0)
      #expect(report.incompleteScanCount == 1)
    }
  }

  @Test("An incomplete sample is skipped without replacing the baseline")
  func incompleteSampleIsSkipped() {
    var armed = false
    let report = run([TestInventory.snapshot([original]), TestInventory.snapshot(complete: false),
      TestInventory.snapshot([original, addition])], marker: 0) { armed = true }
    #expect(armed)
    #expect(report.status == .detected)
    #expect(report.completedScanCount == 3)
    #expect(report.completeScanCount == 2)
    #expect(report.incompleteScanCount == 1)
    #expect(report.cannotCompleteApplicationScanCount == 1)
    #expect(report.messagingTimeoutMilliseconds == 200)
    #expect(report.detectedChangeKind == .created)
  }

  @Test("Repeated incomplete samples time out without fabricated additions")
  func incompleteSamplesTimeOut() {
    let report = run([TestInventory.snapshot([original]), TestInventory.snapshot(complete: false)],
      marker: 1_000_000_000, timeout: 2, times: [1_000_000_000, 2_000_000_000, 3_000_000_000])
    #expect(report.status == .additionTimedOut)
    #expect(report.incompleteScanCount == 1)
    #expect(report.detectedChangeKind == nil)
  }

  @Test("A marker newer than a clock sample cannot underflow")
  func futureMarkerDoesNotUnderflow() {
    let baseline = TestInventory.snapshot([original])
    let report = run([baseline, baseline], marker: 200, timeout: 0.5, times: [100, 150, 160, 1_000_000_300])
    #expect(report.status == .additionTimedOut)
    #expect(report.markerToDetectionMilliseconds == nil)
  }

  private func run(_ samples: [InventorySnapshot], marker: UInt64?, timeout: Double = 60,
    times: [UInt64] = [0, 1_000_000, 2_000_000, 3_000_000, 4_000_000], onArmed: () -> Void = {})
    -> AdditionValidationReport {
    let clock = Script(times, fallback: .max)
    let scanner = Script(samples, fallback: TestInventory.snapshot(permission: .denied, complete: false))
    let runner = AdditionValidationRunner(scanner: scanner, uptimeNanoseconds: clock.next, sleep: { _ in })
    return runner.run(intervalSeconds: 0.25, timeoutSeconds: timeout, targetBundleIdentifier: "example.target",
      markerUptimeNanoseconds: { marker }, onArmed: onArmed)
  }
}

private final class Script<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var values: ArraySlice<Value>
  private let fallback: Value
  init(_ values: [Value], fallback: Value) {
    self.values = values[...]
    self.fallback = fallback
  }

  func next() -> Value {
    lock.withLock {
      guard let value = values.popFirst() else {
        Issue.record("Unexpected extra read from the scripted \(Value.self) sequence.")
        return fallback
      }
      return value
    }
  }
}

extension Script: InventoryScanning where Value == InventorySnapshot {
  func scan(promptForPermission: Bool) -> InventorySnapshot { next() }
}
