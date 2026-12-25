import Foundation
import InventoryIdentityCore

enum AdditionValidationStatus: String, Codable, Sendable {
  case detected, accessibilityDenied, inventoryIncomplete, markerTimedOut, additionTimedOut
}

struct ValidationEnvironment: Codable, Equatable, Sendable {
  let operatingSystem: String
  let architecture: String

  static var current: Self {
    #if arch(arm64)
      let architecture = "arm64"
    #elseif arch(x86_64)
      let architecture = "x86_64"
    #else
      let architecture = "unknown"
    #endif
    return Self(operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString, architecture: architecture)
  }
}

/// Gate A reports only counters and timings. Never retain identities or AX text here.
struct AdditionValidationReport: Encodable, Equatable, Sendable {
  let scenario = "new-item-detection"
  let status: AdditionValidationStatus
  let environment: ValidationEnvironment
  let intervalMilliseconds: Double
  let timeoutSeconds: Double
  let completedScanCount: Int
  let completeScanCount: Int
  let incompleteScanCount: Int
  let cannotCompleteApplicationScanCount: Int
  let messagingTimeoutMilliseconds: Double
  let markerToDetectionMilliseconds: Double?
  let averageScanMilliseconds: Double
  let maximumScanMilliseconds: Double
  let detectedChangeKind: SnapshotChangeKind?
}

struct AdditionChangeEvaluator: Sendable {
  func relevantAddition(in changes: [SnapshotChange], targetBundleIdentifier: String?) -> SnapshotChange? {
    changes.first { isAddition($0, target: targetBundleIdentifier) }
  }

  func relevantAdditions(in changes: [SnapshotChange], targetBundleIdentifier: String?) -> [SnapshotChange] {
    changes.filter { isAddition($0, target: targetBundleIdentifier) }
  }

  private func isAddition(_ change: SnapshotChange, target: String?) -> Bool {
    switch change.kind {
    case .created:
      return target == nil || change.identity?.bundleIdentifier == target
    case .ambiguousInventoryChanged:
      guard let before = change.previousCount, let after = change.currentCount, after > before else { return false }
      return target == nil || change.runtimeGroup?.bundleIdentifier == target
    default:
      return false
    }
  }
}

struct AdditionValidationRunner {
  let scanner: any InventoryScanning
  let uptimeNanoseconds: @Sendable () -> UInt64
  let sleep: @Sendable (Double) -> Void

  func run(intervalSeconds: Double, timeoutSeconds: Double, targetBundleIdentifier: String?,
    promptForPermission: Bool = false, markerUptimeNanoseconds: () -> UInt64?,
    onArmed: () -> Void = {}) -> AdditionValidationReport {
    precondition(intervalSeconds > 0 && timeoutSeconds > 0 && targetBundleIdentifier?.isEmpty == false)
    var count = 0, incomplete = 0, cannotComplete = 0
    var total = 0.0, maximum = 0.0
    func sample(prompt: Bool = false) -> InventorySnapshot {
      let snapshot = scanner.scan(promptForPermission: prompt)
      count += 1
      if snapshot.completeness == .incomplete { incomplete += 1 }
      cannotComplete += snapshot.metrics.cannotCompleteApplicationCount
      total += snapshot.metrics.durationMilliseconds
      maximum = max(maximum, snapshot.metrics.durationMilliseconds)
      return snapshot
    }

    let initial = sample(prompt: promptForPermission)
    func report(_ status: AdditionValidationStatus, latency: Double? = nil,
      kind: SnapshotChangeKind? = nil) -> AdditionValidationReport {
      AdditionValidationReport(status: status, environment: .current,
        intervalMilliseconds: intervalSeconds * 1_000, timeoutSeconds: timeoutSeconds,
        completedScanCount: count, completeScanCount: count - incomplete, incompleteScanCount: incomplete,
        cannotCompleteApplicationScanCount: cannotComplete,
        messagingTimeoutMilliseconds: initial.metrics.messagingTimeoutMilliseconds,
        markerToDetectionMilliseconds: latency, averageScanMilliseconds: total / Double(count),
        maximumScanMilliseconds: maximum, detectedChangeKind: kind)
    }
    guard initial.permission == .granted else { return report(.accessibilityDenied) }
    guard initial.completeness == .complete else { return report(.inventoryIncomplete) }

    var tracker = CompleteSnapshotChangeTracker()
    _ = tracker.changes(for: initial)
    onArmed()
    let start = uptimeNanoseconds()
    func elapsed(since origin: UInt64) -> Double {
      let now = uptimeNanoseconds()
      return now > origin ? Double(now - origin) / 1_000_000 : 0
    }
    func timeout() -> AdditionValidationStatus? {
      let marker = markerUptimeNanoseconds()
      guard elapsed(since: marker ?? start) >= timeoutSeconds * 1_000 else { return nil }
      return marker == nil ? .markerTimedOut : .additionTimedOut
    }

    while true {
      if let status = timeout() { return report(status) }
      sleep(intervalSeconds)
      let current = sample()
      guard current.permission == .granted else { return report(.accessibilityDenied) }
      guard current.completeness == .complete else { continue }
      if let status = timeout() { return report(status) }
      let changes = tracker.changes(for: current)
      guard let marker = markerUptimeNanoseconds(),
        let addition = AdditionChangeEvaluator().relevantAddition(in: changes,
          targetBundleIdentifier: targetBundleIdentifier) else { continue }
      return report(.detected, latency: elapsed(since: marker), kind: addition.kind)
    }
  }
}
