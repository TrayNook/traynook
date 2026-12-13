import ApplicationServices
import Foundation

/// Layout can work around a timed-out owner only when its entire footprint
/// is represented by a protected obstacle. This never completes an AX scan.
public enum LayoutReadiness: Sendable {
  case unavailable, protectedTimeouts, complete
}

extension InventorySnapshot {
  /// Failure details are bounded. Missing details, mixed failures or a scan
  /// cut short by its deadline cannot establish which owners failed.
  public var timedOutOwners: [AccessibilityScanFailure]? {
    let failures = metrics.firstFailures
    guard permission == .granted, completeness == .incomplete, !metrics.budgetExceeded,
      !failures.isEmpty, failures.count == metrics.incompleteApplicationCount,
      failures.count == metrics.cannotCompleteApplicationCount,
      Set(failures.map(\.processIdentifier)).count == failures.count,
      failures.allSatisfy({ !$0.budgetExceeded && $0.processIdentifier > 0
        && $0.errorCode == AXError.cannotComplete.rawValue
        && ($0.operation == .message || $0.operation == .actions) }) else { return nil }
    return failures
  }

  public var layoutReadiness: LayoutReadiness {
    guard permission == .granted, Date().timeIntervalSince(capturedAt) <= 3,
      !metrics.budgetExceeded else { return .unavailable }
    if completeness == .complete { return .complete }
    guard let failures = timedOutOwners, let windows = statusWindows, !windows.isEmpty,
      Set(windows.map(\.windowIdentifier)).count == windows.count,
      Set(windows.map(\.processIdentifier)).count == metrics.inspectedApplicationCount,
      items.count == metrics.sourceItemCount,
      windows.allSatisfy({ $0.windowIdentifier > 0 && $0.processIdentifier > 0 && $0.frame.isUsable
        && statusWindowRuntimeIDs.contains($0.windowIdentifier) }) else { return .unavailable }

    for failure in failures {
      guard let bundle = failure.bundleIdentifier, !bundle.isEmpty else { return .unavailable }
      let owned = windows.filter { $0.processIdentifier == failure.processIdentifier }
      let matches = items.filter {
        $0.observation.processIdentifier == failure.processIdentifier || $0.observation.bundleIdentifier == bundle
      }
      // Never infer sibling identities from a partial tree. The scanner clips
      // vertical padding to the AX row but preserves the full horizontal span.
      guard owned.count == 1, let window = owned.first, window.isOnscreen,
        matches.count == 1, let item = matches.first, item.manageability.status == .protected,
        item.observation.role == "UnverifiedStatusWindow", item.observation.isOnscreen == true,
        item.observation.processIdentifier == failure.processIdentifier, item.observation.bundleIdentifier == bundle,
        item.observation.statusWindowIdentifier == window.windowIdentifier,
        let frame = item.observation.frame, frame.isUsable, frame.x == window.frame.x,
        frame.width == window.frame.width, window.frame.contains(frame) else { return .unavailable }
    }
    return .protectedTimeouts
  }
}
