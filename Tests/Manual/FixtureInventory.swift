import InventoryIdentityCore

/// Retry only a read, within the original scan budget. A complete snapshot
/// with the wrong identity or geometry must fail the check immediately.
func readFixtureInventory() async throws -> InventorySnapshot {
  let deadline = ContinuousClock.now.advanced(by: .seconds(AccessibilityInventoryTuning.defaultScanBudgetSeconds))
  let first = await Task.detached { AccessibilityInventoryScanner().scan() }.value
  guard first.permission == .granted, first.completeness == .incomplete else { return first }
  try await Task.sleep(for: .milliseconds(50))
  guard let budget = NativeMenuBarController.scanBudget(until: deadline) else { return first }
  print("RETRY: incomplete fixture inventory, failures=\(first.metrics.firstFailures.map(\.operation))")
  return await Task.detached { AccessibilityInventoryScanner(scanBudgetSeconds: budget).scan() }.value
}
