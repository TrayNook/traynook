import Foundation
import Testing

@testable import InventoryIdentityCore

@Suite("Identity and inventory logic")
struct IdentityAssessorTests {
  private let assessor = IdentityAssessor()
  private let differ = SnapshotDiffer()

  @Test("Sparse changes stay in key order and keep process, order and metadata updates together")
  func orderedChanges() {
    func source(_ name: String, _ pid: Int32, _ order: Int) -> RawSourceItemObservation {
      RawSourceItemObservation(runtimeID: "\(pid)", processIdentifier: pid, bundleIdentifier: " \(name) ",
        applicationName: nil, role: "AXMenuBarItem", frame: nil, actions: [],
        metadata: .init(title: "\(pid)"), observedOrder: order)
    }
    let before = assessor.classify([source("z", 10, 0), source("b", 20, 1), source("same", 30, 2)])
    let after = assessor.classify([source("a", 40, 1), source("b", 50, 0), source("same", 30, 2)])
    #expect(after.map(\.observation.runtimeID) == ["50", "40", "30"])
    let changes = differ.changes(from: before, to: after)
    #expect(changes.compactMap(\.identity?.bundleIdentifier) == ["a", "b", "b", "b", "z"])
    #expect(changes.map(\.kind) == [.created, .processReplaced, .orderChanged, .runtimeMetadataChanged, .removed])
    #expect(differ.changes(from: [], to: Array(repeating: before[0], count: 3)).isEmpty)
  }

  @Test("Unique AX identifiers distinguish two items across relaunch and text changes")
  func uniqueDiscriminatorsSurviveRelaunch() {
    let before = assessor.classify(Self.relaunchBefore)
    let after = assessor.classify(Self.relaunchAfter)

    #expect(
      before.map(\.identity.status) == [
        .provisionalDiscriminator,
        .provisionalDiscriminator,
      ])
    #expect(
      before.compactMap(\.identity.provisionalKey)
        == after.compactMap(\.identity.provisionalKey)
    )

    let changes = differ.changes(from: before, to: after)
    #expect(changes.filter { $0.kind == .created }.isEmpty)
    #expect(changes.filter { $0.kind == .removed }.isEmpty)
    #expect(changes.filter { $0.kind == .processReplaced }.count == 2)
    #expect(changes.filter { $0.kind == .runtimeMetadataChanged }.count == 2)
  }

  @Test("Indistinguishable duplicate items remain Ambiguous")
  func duplicatesRemainAmbiguous() {
    let items = assessor.classify(Self.ambiguousDuplicates)

    #expect(items.count == 2)
    #expect(items.allSatisfy { $0.identity.status == .ambiguous })
    #expect(items.allSatisfy { $0.identity.provisionalKey == nil })
  }

  @Test("Ambiguous groups ignore order but count every occurrence of a runtime ID")
  func repeatedRuntimeIDs() {
    let pair = assessor.classify(Self.ambiguousDuplicates)
    let before = pair + [pair[0]]
    #expect(differ.changes(from: before, to: [pair[0]] + pair).isEmpty)
    let changes = differ.changes(from: before, to: pair + [pair[1]])
    #expect(changes.map(\.kind) == [.ambiguousInventoryChanged])
  }

  @Test("A newly observed bundle is reported as a created Source Item")
  func detectsCreatedItem() {
    let before = assessor.classify(Self.relaunchBefore)
    let after = assessor.classify(
      Self.relaunchBefore + [Self.createdItem]
    )

    let changes = differ.changes(from: before, to: after)

    #expect(changes.filter { $0.kind == .created }.count == 1)
    #expect(
      changes.first { $0.kind == .created }?.identity?.bundleIdentifier
        == "example.new-item"
    )
  }

  @Test("Adding a second item from a running app preserves the first identity")
  func detectsNewSiblingWithoutReplacingExistingIdentity() {
    let first = Self.relaunchBefore[0]
    let second = Self.relaunchBefore[1]
    let before = assessor.classify([first])
    let after = assessor.classify([first, second])

    let changes = differ.changes(from: before, to: after)

    #expect(changes.filter { $0.kind == .created }.count == 1)
    #expect(changes.filter { $0.kind == .removed }.isEmpty)
    #expect(
      changes.first { $0.kind == .created }?.identity?.discriminatorCandidate
        == "timer.secondary"
    )
  }

  @Test("Adding an indistinguishable sibling reports a bundle inventory change")
  func detectsAmbiguousSiblingInventoryChange() throws {
    let duplicates = Self.ambiguousDuplicates
    let before = assessor.classify([duplicates[0]])
    let after = assessor.classify(duplicates)

    let changes = differ.changes(from: before, to: after)
    let inventoryChange = try #require(
      changes.first { $0.kind == .ambiguousInventoryChanged }
    )

    #expect(changes.allSatisfy { $0.kind != .removed })
    #expect(inventoryChange.identity == nil)
    #expect(
      inventoryChange.runtimeGroup?.bundleIdentifier
        == "example.indistinguishable"
    )
    #expect(inventoryChange.previousCount == 1)
    #expect(inventoryChange.currentCount == 2)
  }

  @Test("Siblings without identifiers are ranked by status-window creation order")
  func siblingsRankedByWindowOrder() {
    let duplicates = Self.ambiguousDuplicates
    let withWindows = duplicates.enumerated().map { index, raw in
      // Observed right-to-left on purpose: physical order must not matter.
      sibling(raw, window: UInt32(200 - index), x: Double(100 * index))
    }
    let items = assessor.classify(withWindows)

    #expect(items.allSatisfy { $0.identity.status == .provisionalDiscriminator })
    #expect(Set(items.compactMap(\.identity.persistentKey)).count == 2)
    let keys = items.sorted { $0.observation.statusWindowIdentifier! < $1.observation.statusWindowIdentifier! }
      .map(\.identity.persistentKey)
    #expect(keys == ["example.indistinguishable#w0", "example.indistinguishable#w1"])

    let relaunched = duplicates.enumerated().map { index, raw in
      sibling(raw, window: UInt32(900 - index), x: Double(100 * index), pid: 77)
    }
    let changes = differ.changes(from: items, to: assessor.classify(relaunched))
    #expect(changes.filter { $0.kind == .created || $0.kind == .removed }.isEmpty)
    #expect(changes.filter { $0.kind == .processReplaced }.count == 2)

    let partial = [withWindows[0], sibling(duplicates[1], window: nil, x: 100)]
    #expect(assessor.classify(partial).allSatisfy { $0.identity.status == .ambiguous })
    let duplicateWindows = [withWindows[0], sibling(duplicates[1], window: 200, x: 100)]
    #expect(assessor.classify(duplicateWindows).allSatisfy { $0.identity.status == .ambiguous })
  }

  @Test("Identifier and rank keys are namespaced, unique, and never alias the plain bundle key")
  func mixedSiblingKeys() {
    let duplicates = Self.ambiguousDuplicates
    let named = sibling(duplicates[0], window: 5, x: 0, identifier: "w1")
    let unnamed = sibling(duplicates[1], window: 6, x: 100)
    let spaced = sibling(duplicates[1], window: 7, x: 200, identifier: "has space", runtimeID: "303:7")
    let items = assessor.classify([named, unnamed, spaced])
    let keys = Dictionary(uniqueKeysWithValues: items.map { ($0.observation.runtimeID, $0.identity.persistentKey) })
    #expect(keys[named.runtimeID] == "example.indistinguishable#ax:w1")
    #expect(keys[unnamed.runtimeID] == "example.indistinguishable#w1")
    #expect(keys[spaced.runtimeID] == "example.indistinguishable#w2")
    #expect(Set(keys.values.compactMap { $0 }).count == 3)
    #expect(!keys.values.contains("example.indistinguishable"))

    // Two siblings sharing one identifier fall back to rank; a third unique one keeps its identifier.
    let shared = assessor.classify([
      sibling(duplicates[0], window: 5, x: 0, identifier: "same"),
      sibling(duplicates[1], window: 6, x: 100, identifier: "same"),
      sibling(duplicates[1], window: 7, x: 200, identifier: "other", runtimeID: "303:7"),
    ])
    #expect(Set(shared.compactMap(\.identity.persistentKey)) == [
      "example.indistinguishable#w0", "example.indistinguishable#w1", "example.indistinguishable#ax:other",
    ])

    // A missing window on the identifier-bearing sibling leaves the others Ambiguous.
    let missing = assessor.classify([
      sibling(duplicates[0], window: nil, x: 0, identifier: "named"),
      sibling(duplicates[1], window: 6, x: 100),
    ])
    #expect(missing.map(\.identity.persistentKey) == ["example.indistinguishable#ax:named", nil])

    // An alone item keeps the plain bundle key even with an identifier; overlong identifiers are not persisted.
    let alone = assessor.classify([sibling(duplicates[0], window: 5, x: 0, identifier: String(repeating: "a", count: 65))])
    #expect(alone[0].identity.persistentKey == "example.indistinguishable")
    #expect(assessor.persistableIdentifier(String(repeating: "a", count: 65)) == nil)
    #expect(assessor.persistableIdentifier(" ok.id-1_ ") == "ok.id-1_")
    #expect(assessor.persistableIdentifier("naïve") == nil)
  }

  @Test("An AX identifier that looks like a rank cannot mask a sibling's arrival or replacement")
  func rankLikeAXIdentifier() {
    let raw = Self.ambiguousDuplicates
    let named = sibling(raw[0], window: 5, x: 0, identifier: "w1")
    let ranked = sibling(raw[1], window: 6, x: 100)
    let pair = assessor.classify([named, ranked])
    let created = differ.changes(from: [], to: pair)
    #expect(created.map(\.kind) == [.created, .created])
    #expect(Set(created.compactMap(\.identity)).count == 2)
    #expect(Set(created.compactMap(\.currentIndex)) == [0, 1])

    let addition = differ.changes(from: assessor.classify([named]), to: pair)
    #expect(addition.map(\.kind) == [.created])
    #expect(addition.first?.currentIndex == 1)

    let replaced = sibling(raw[1], window: 7, x: 100)
    let updates = differ.changes(from: pair, to: assessor.classify([named, replaced]))
    #expect(updates.map(\.kind) == [.runtimeMetadataChanged])
    #expect(updates.first?.previousIndex == 1 && updates.first?.currentIndex == 1)
  }

  @Test("Status windows without a verified AX item neither rank siblings nor get a saved key",
    arguments: [nil, "window:3"] as [String?])
  func unverifiedWindowsStayRuntimeOnly(_ identifier: String?) {
    let duplicates = Self.ambiguousDuplicates
    let item = sibling(duplicates[0], window: 9, x: 0, identifier: identifier)
    let panel = RawSourceItemObservation(runtimeID: "303:window:3", processIdentifier: 303,
      bundleIdentifier: item.bundleIdentifier, applicationName: item.applicationName,
      role: "UnverifiedStatusWindow", frame: ItemFrame(x: 300, y: 0, width: 200, height: 24),
      actions: [], metadata: LiveAccessibilityMetadata(), observedOrder: 1, statusWindowIdentifier: 3)
    let classified = assessor.classify([item, panel])
    let byID = Dictionary(uniqueKeysWithValues: classified.map { ($0.observation.runtimeID, $0) })
    #expect(byID[item.runtimeID]?.identity.persistentKey == "example.indistinguishable")
    #expect(byID[panel.runtimeID]?.identity.persistentKey == nil)
    #expect(byID[panel.runtimeID]?.identity.status != .ambiguous)
    #expect(byID[panel.runtimeID]?.manageability == .protected)
    // The panel appearing must not re-key the verified item.
    let changes = differ.changes(from: assessor.classify([item]), to: classified)
    #expect(changes.filter { $0.kind == .created }.count == 1)
    #expect(changes.first { $0.kind == .created }?.identity?.discriminatorCandidate == "window:3")
    #expect(changes.filter { $0.kind == .removed }.isEmpty)
  }

  @Test("An owner with no AX items cannot claim a singleton or ranked keys through its windows",
    arguments: [[Int32(301)], [301, 301], [301, 302]])
  func unverifiedOwnerStaysRuntimeOnly(_ processes: [Int32]) {
    let windows = processes.enumerated().map { index, pid in
      RawSourceItemObservation(runtimeID: "\(pid):window:\(index + 1)", processIdentifier: pid,
        bundleIdentifier: "example.starting", applicationName: nil, role: "UnverifiedStatusWindow",
        frame: ItemFrame(x: Double(300 + 24 * index), y: 0, width: 24, height: 24), actions: [],
        metadata: LiveAccessibilityMetadata(), observedOrder: index, isOnscreen: true,
        statusWindowIdentifier: UInt32(index + 1))
    }
    let items = assessor.classify(windows)
    #expect(items.map(\.observation) == windows)
    #expect(items.allSatisfy { $0.manageability == .protected && $0.identity.persistentKey == nil })
    #expect(items.compactMap(\.identity.provisionalKey?.discriminatorCandidate)
      == windows.indices.map { "window:\($0 + 1)" })
  }

  private func sibling(_ raw: RawSourceItemObservation, window: UInt32?, x: Double,
    pid: Int32? = nil, identifier: String? = nil, runtimeID: String? = nil) -> RawSourceItemObservation {
    RawSourceItemObservation(runtimeID: runtimeID ?? "\(pid ?? raw.processIdentifier):\(x)",
      processIdentifier: pid ?? raw.processIdentifier,
      bundleIdentifier: raw.bundleIdentifier, applicationName: raw.applicationName,
      role: raw.role, frame: ItemFrame(x: x, y: 0, width: 24, height: 24),
      actions: raw.actions,
      metadata: LiveAccessibilityMetadata(identifierCandidate: identifier, title: raw.metadata.title),
      observedOrder: raw.observedOrder, statusWindowIdentifier: window)
  }

  @Test("Physical ordering remains total when geometry is missing")
  func ordersMixedGeometryDeterministically() {
    let observations = [
      observation(
        runtimeID: "z-framed-first",
        frame: ItemFrame(x: 10, y: 0, width: 20, height: 20)
      ),
      observation(runtimeID: "a-unframed", frame: nil),
      observation(
        runtimeID: "b-framed-second",
        frame: ItemFrame(x: 20, y: 0, width: 20, height: 20)
      ),
    ]

    #expect(
      physicallyOrdered(observations).map(\.runtimeID) == [
        "z-framed-first",
        "b-framed-second",
        "a-unframed",
      ])
  }

  @Test("Missing geometry is classified as Protected without moving the item")
  func missingGeometryIsProtected() {
    let raw = RawSourceItemObservation(
      runtimeID: "500:0",
      processIdentifier: 500,
      bundleIdentifier: "example.protected",
      applicationName: "Protected",
      role: "AXMenuBarItem",
      frame: nil,
      actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(),
      observedOrder: 0
    )

    let item = assessor.classify([raw]).first

    #expect(item?.manageability == .protected)
  }

  @Test("Apple system controls remain Protected even with geometry and AXPress")
  func systemControlsAreProtected() throws {
    let raw = RawSourceItemObservation(
      runtimeID: "500:0",
      processIdentifier: 500,
      bundleIdentifier: "com.apple.controlcenter",
      applicationName: "Control Center",
      role: "AXMenuBarItem",
      frame: ItemFrame(x: 800, y: 0, width: 24, height: 24),
      actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(identifierCandidate: "system.control"),
      observedOrder: 0
    )
    let items = assessor.classify([raw])
    let identity = try #require(items.first?.identity.provisionalKey)

    #expect(items.first?.manageability == .protected)
    #expect(throws: SafeDefaultCorrectionPlanningError.targetProtected) {
      try PointerEventSpecification.dragToMenuBar(
        target: identity,
        in: items,
        boundaryFrame: ItemFrame(x: 900, y: 0, width: 24, height: 24),
        launcherFrame: ItemFrame(x: 924, y: 0, width: 24, height: 24),
        safeMenuBarFrame: ItemFrame(x: 700, y: 0, width: 300, height: 24)
      )
    }
  }

  @Test("Finite coordinates whose edges overflow are not usable geometry")
  func overflowingGeometryIsProtected() {
    let frame = ItemFrame(
      x: .greatestFiniteMagnitude,
      y: 0,
      width: .greatestFiniteMagnitude,
      height: 24
    )
    let items = assessor.classify([observation(runtimeID: "500:0", frame: frame)])

    #expect(!frame.isUsable)
    #expect(items.first?.manageability == .protected)
  }

  private func observation(
    runtimeID: String,
    frame: ItemFrame?
  ) -> RawSourceItemObservation {
    RawSourceItemObservation(
      runtimeID: runtimeID,
      processIdentifier: 500,
      bundleIdentifier: "example.order",
      applicationName: "Order",
      role: "AXMenuBarItem",
      frame: frame,
      actions: ["AXPress"],
      metadata: LiveAccessibilityMetadata(),
      observedOrder: 0
    )
  }

  private static func source(_ pid: Int32, _ order: Int, _ bundle: String, _ app: String,
    x: Double, width: Double = 24, id: String? = nil, title: String, label: String? = nil) -> RawSourceItemObservation {
    .init(runtimeID: "\(pid):\(order)", processIdentifier: pid, bundleIdentifier: bundle,
      applicationName: app, role: "AXMenuBarItem", frame: .init(x: x, y: 0, width: width, height: 24),
      actions: ["AXPress"], metadata: .init(identifierCandidate: id, title: title, label: label), observedOrder: order)
  }

  private static let relaunchBefore = [
    source(101, 0, "example.timer", "Timer", x: 1000, id: "timer.primary", title: "01:00", label: "One minute"),
    source(101, 1, "example.timer", "Timer", x: 1024, width: 36, id: "timer.secondary", title: "Work", label: "Work timer"),
  ]
  private static let relaunchAfter = [
    source(202, 0, "example.timer", "Timer", x: 960, width: 52, id: "timer.primary", title: "59:59", label: "Almost one hour"),
    source(202, 1, "example.timer", "Timer", x: 1012, width: 48, id: "timer.secondary", title: "Break", label: "Break timer"),
  ]
  private static let ambiguousDuplicates = [
    source(303, 0, "example.indistinguishable", "Indistinguishable", x: 1000, title: "A"),
    source(303, 1, "example.indistinguishable", "Indistinguishable", x: 1024, title: "B"),
  ]
  private static let createdItem = source(404, 0, "example.new-item", "New Item", x: 936, title: "Ready", label: "New item")
}
