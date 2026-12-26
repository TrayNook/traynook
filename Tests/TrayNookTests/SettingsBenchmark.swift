import AppKit
import InventoryIdentityCore
import Testing

@testable import TrayNook

extension StatusBarFixture {
  /// Use realistic icons without reading the user's placements into the model.
  func settingsBenchmark(includeSystemApps: Bool) throws -> (model: AppModel, bundleCount: Int) {
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/io.github.mahenzon.TrayNook.dev/layout.json")
    let layout = (try? LayoutStore(url: url).load()) ?? SavedLayout()
    var candidates = Set(layout.items.map { AppModel.bundle(ofKey: $0.id) })
    candidates.formUnion(["com.raycast.macos", "org.mozilla.firefox", "com.microsoft.VSCode"])
    if includeSystemApps { candidates.formUnion(["com.apple.finder", "com.apple.Safari", "com.apple.systempreferences"]) }
    var bundles = Array(candidates.filter {
      (includeSystemApps || !$0.hasPrefix("com.apple.")) && NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
    }.sorted().prefix(10))
    if !includeSystemApps && bundles.isEmpty { bundles = ["example.fixture"] }
    try #require(!bundles.isEmpty, "The opening benchmark needs at least one installed application icon.")
    let observations = (0..<30).map { index in
      RawSourceItemObservation(runtimeID: "fixture:\(index)", processIdentifier: 100,
        bundleIdentifier: bundles[index % bundles.count], applicationName: "Fixture \(index)",
        role: "AXMenuBarItem",
        frame: ItemFrame(x: 1000 + Double(index) * 28, y: 0, width: 24, height: 24),
        actions: ["AXPress"],
        metadata: LiveAccessibilityMetadata(identifierCandidate: "source-\(index)"),
        observedOrder: index)
    }
    let inventory = IdentityAssessor().classify(observations)
    let model = AppModel(native: native, store: nil,
      loginItemStatus: LoginItemStatus(read: { .notRegistered }, register: {}, unregister: {}),
      currentAccessibilityPermission: { true })
    model.permissionGranted = true
    model.scanComplete = true
    model.layout = SavedLayout(rowCapacity: 9, items: inventory.enumerated().compactMap { index, item in
      guard let key = item.identity.persistentKey else { return nil }
      return SavedItem(id: key, placement: index < 10 ? .menuBar : index < 25 ? .dropdown : .alwaysHidden)
    })
    model.items = inventory
    return (model, bundles.count)
  }
}

@MainActor
final class HeartbeatMeasurements {
  var gaps: [Double] = []
  var warmedGaps: [Double] = []
  private var previous = ContinuousClock.now
  private var warmed = false

  func beginWarmed() {
    previous = .now
    warmed = true
  }

  func tick() {
    let now = ContinuousClock.now
    let gap = milliseconds(previous.duration(to: now))
    gaps.append(gap)
    if warmed { warmedGaps.append(gap) }
    previous = now
  }
}

func milliseconds(_ duration: Duration) -> Double {
  let parts = duration.components
  return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
}
