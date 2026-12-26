import Foundation
import InventoryIdentityCore
import Testing

@testable import TrayNook

@Suite("Bounded local diagnostic history")
struct DiagnosticHistoryTests {
  private let now = Date(timeIntervalSince1970: 1_794_000_000)

  @Test("An orderly quit persists the app build and pending events before a new process reads them")
  func appSession() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.lifecycle, outcome: .started, build: 156)
    history.record(.lifecycle, outcome: .suspended)
    history.record(.lifecycle, outcome: .resumed)
    history.recordAppExit(build: 156)

    let reopened = DiagnosticHistory(url: url, now: { now })
    let events = try await reopened.read()
    #expect(events.map(\.outcome) == [.started, .suspended, .resumed, .completed])
    #expect(events.allSatisfy { $0.category == .lifecycle })
    #expect(events.map(\.build) == [156, nil, nil, 156])
  }

  @Test("Extended limits require the local preference and development identity")
  func localLimitsAreScoped() {
    for bundle in ["io.github.mahenzon.TrayNook", "example.fixture", "io.github.mahenzon.TrayNook.dev"] {
      for enabled in [false, true] {
        let limits = DiagnosticHistory.limits(for: bundle, extendedLocally: enabled)
        let extended = bundle == "io.github.mahenzon.TrayNook.dev" && enabled
        #expect(limits.maximumBytes == (extended ? 32 * 1_048_576 : 1_048_576))
        #expect(limits.retention == TimeInterval(extended ? 30 : 7) * 86400)
      }
    }
  }

  @Test("Local retention keeps older evidence across restart and expires records after thirty days")
  func extendedRetention() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let limits = DiagnosticHistory.limits(for: "io.github.mahenzon.TrayNook.dev", extendedLocally: true)
    let old = DiagnosticHistory(url: url, now: { now.addingTimeInterval(-10 * 86400) })
    old.record(.layout, outcome: .completed)
    _ = try await old.read()
    let before = try Data(contentsOf: url)
    let history = DiagnosticHistory(url: url, maximumBytes: limits.maximumBytes,
      retention: limits.retention, now: { now })
    #expect(try await history.read().count == 1)
    #expect(try Data(contentsOf: url) == before)
    let expired = DiagnosticHistory(url: url, maximumBytes: limits.maximumBytes,
      retention: limits.retention, now: { now.addingTimeInterval(21 * 86400) })
    #expect(try await expired.read().isEmpty)
    #expect(try await DiagnosticHistory(url: url, now: { now }).read().isEmpty)
  }

  @Test("History preserves event order and fixed result codes across a restart")
  func preservesOrder() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url, now: { now })
    let interaction = UUID()
    history.record(.selectedReturn, outcome: .started, bundleIdentifier: "example.source", operationID: interaction)
    history.record(.selectedReturn, outcome: .deferred, reason: .inventoryUnavailable, operationID: interaction)
    history.record(.selectedReturn, outcome: .completed, operationID: interaction)
    let events = try await history.read()
    #expect(events.map(\.outcome) == [.started, .deferred, .completed])
    #expect(events.allSatisfy { $0.operationID == interaction })
    #expect(try await DiagnosticHistory(url: url, now: { now }).read() == events)
  }

  @Test("Control and source refusals retain a fixed reason without recording item text",
    arguments: [DiagnosticHistory.Reason.controlPlacementRefused, .unsafeConcealment,
      .unsafeControlGeometry, .sourceWindowUnavailable])
  func preservesFixedRefusalReason(_ reason: DiagnosticHistory.Reason) async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.layout, outcome: .failed, reason: reason, operation: .savedLayout,
      bundleIdentifier: "Private item title\nBearer private-token")
    let events = try await history.read()
    let event = try #require(events.first)
    #expect(event.operation == .savedLayout)
    #expect(event.reason == reason)
    #expect(event.bundleIdentifier == nil)
    let stored = try String(contentsOf: url, encoding: .utf8)
    #expect(!stored.contains("Private"))
    #expect(!stored.contains("Bearer"))
    #expect(!stored.contains("private-token"))
    #expect(try await DiagnosticHistory(url: url, now: { now }).read() == events)
  }

  @Test("Only bundle identifiers and structured finite metrics cross the persistent boundary")
  func fixedSchema() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.inventory, outcome: .deferred, reason: .scanIncomplete,
      bundleIdentifier: "Private item title\nBearer private-token",
      metrics: ScanMetrics(durationMilliseconds: .infinity, inspectedApplicationCount: 2,
        sourceItemCount: 1, firstFailures: [AccessibilityScanFailure(processIdentifier: 10,
          bundleIdentifier: "Private label", operation: .message, errorCode: -25204,
          elapsedMilliseconds: .nan, budgetExceeded: false)]), scanAgeMilliseconds: .nan)
    let events = try await history.read()
    let event = try #require(events.first)
    #expect(event.bundleIdentifier == nil)
    #expect(event.scanAgeMilliseconds == nil)
    #expect(event.metrics?.durationMilliseconds == 0)
    #expect(event.metrics?.firstFailures.first?.bundleIdentifier == nil)
    let stored = try String(contentsOf: url, encoding: .utf8)
    #expect(!stored.contains("Private"))
    #expect(!stored.contains("Bearer"))
    #expect(!stored.contains("private-token"))
  }

  @Test("Version-one history keeps legacy records and distinguishes layout operation contexts")
  func preservesOperationContexts() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let timestamp = now.timeIntervalSinceReferenceDate
    let records = ["{\"schemaVersion\":1}",
      "{\"timestamp\":\(timestamp),\"category\":\"layout\",\"outcome\":\"completed\"}"]
      + ["savedLayout", "placement", "menuBarOrder"].map {
        "{\"timestamp\":\(timestamp),\"category\":\"layout\",\"outcome\":\"failed\",\"reason\":\"unknown\",\"operation\":\"\($0)\"}"
      }
    let original = Data((records.joined(separator: "\n") + "\n").utf8)
    try original.write(to: url)
    let history = DiagnosticHistory(url: url, now: { now })
    let events = try await history.read()
    #expect(events.count == 4)
    let encoded = try events.map {
      try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as? [String: Any])
    }
    #expect(encoded.first?["operation"] == nil)
    #expect(encoded.dropFirst().compactMap { $0["operation"] as? String }
      == ["savedLayout", "placement", "menuBarOrder"])
    #expect(try Data(contentsOf: url) == original)
    #expect(try await DiagnosticHistory(url: url, now: { now }).read() == events)
  }

  @Test("Inventory reveal detail appends to readable version-one history")
  func preservesInventoryFailureDetail() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let old = DiagnosticHistory(url: url, now: { now })
    old.record(.concealment, outcome: .changed, reason: .inventoryUnavailable)
    _ = try await old.read()
    let original = try Data(contentsOf: url)

    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.concealment, outcome: .changed, reason: .inventoryUnavailable,
      inventoryFailure: .discoveryDeadline)
    _ = try await history.read()
    let events = try await DiagnosticHistory(url: url, now: { now }).read()
    #expect(events.map(\.inventoryFailure) == [nil, .discoveryDeadline])
    #expect(try Data(contentsOf: url).starts(with: original))
  }

  @Test("Legacy visibility refusals survive a restart and new ones sanitize the affected owner")
  func visibilityChangePrivacy() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let original = Data("""
      {"schemaVersion":1}
      {"timestamp":\(now.timeIntervalSinceReferenceDate),"category":"concealment","outcome":"changed","reason":"inventoryUnavailable","inventoryFailure":"nativeInspectionUnavailable","nativeInspectionRefusal":"visibilityChanged"}

      """.utf8)
    try original.write(to: url)
    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.concealment, outcome: .changed, reason: .inventoryUnavailable,
      inventoryFailure: .nativeInspectionUnavailable,
      nativeInspectionFailure: .init(visibilityChange: .becameOnscreen, bundleIdentifier: "Private item title"))
    _ = try await history.read()
    let events = try await DiagnosticHistory(url: url, now: { now }).read()
    #expect(events.map(\.nativeInspectionRefusal) == [.visibilityChanged, .visibilityChanged])
    #expect(events.map(\.nativeVisibilityChange) == [nil, .becameOnscreen])
    #expect(events.allSatisfy { $0.bundleIdentifier == nil })
    let stored = try Data(contentsOf: url)
    #expect(stored.starts(with: original))
    #expect(!String(decoding: stored, as: UTF8.self).contains("Private"))
  }

  @Test("Selected return refusal details are optional in schema-one history")
  func preservesSelectedReturnRefusal() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let old = DiagnosticHistory(url: url, now: { now })
    old.record(.selectedReturn, outcome: .started)
    _ = try await old.read()
    let original = try Data(contentsOf: url)

    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.selectedReturn, outcome: .deferred, reason: .inventoryUnavailable,
      selectedReturnRefusal: .nativeStateChanged)
    history.record(.selectedReturn, outcome: .failed, reason: .unknown,
      selectedReturnRefusal: .returnPosition)
    history.record(.selectedReturn, outcome: .failed, reason: .returnPositionUnverified,
      selectedReturnRefusal: .returnPosition)
    _ = try await history.read()
    let records = try await DiagnosticHistory(url: url, now: { now }).read()
    #expect(records.map(\.selectedReturnRefusal) == [nil, .nativeStateChanged, .returnPosition, .returnPosition])
    #expect(records.map(\.reason) == [nil, .inventoryUnavailable, .unknown, .returnPositionUnverified])

    let data = try Data(contentsOf: url)
    #expect(data.starts(with: original))
    struct LegacyEvent: Decodable {
      let category: DiagnosticHistory.Category
      let outcome: DiagnosticHistory.Outcome
      let reason: DiagnosticHistory.Reason?
    }
    let appended = try #require(data.dropFirst(original.count).split(separator: 10).first)
    let legacyEvent = try JSONDecoder().decode(LegacyEvent.self, from: Data(appended))
    #expect(legacyEvent.category == .selectedReturn)
    #expect(legacyEvent.outcome == .deferred)
    #expect(legacyEvent.reason == .inventoryUnavailable)
  }

  @Test("Control geometry detail can be read by schema-one readers before and after the change")
  func preservesControlGeometryRefusal() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let history = DiagnosticHistory(url: url, now: { now })
    history.record(.layout, outcome: .deferred, reason: .inventoryUnavailable, operation: .savedLayout,
      savedLayoutRefusal: .compactControlGeometry)
    _ = try await history.read()
    let original = try Data(contentsOf: url)

    let geometry = DiagnosticHistory.ControlGeometryRefusal(check: .mirrorUnavailable, control: .separator)
    history.record(.layout, outcome: .deferred, reason: .inventoryUnavailable, operation: .savedLayout,
      savedLayoutRefusal: .compactControlGeometry, controlGeometryRefusal: geometry)
    for visible: Bool? in [nil, false, true] {
      var launcher = DiagnosticHistory.ControlGeometryRefusal(check: .homeOffscreen, control: .launcher)
      launcher.launcherVisibleWithoutSeparator = visible
      history.record(.layout, outcome: .deferred, reason: .inventoryUnavailable, operation: .savedLayout,
        savedLayoutRefusal: .compactControlGeometry, controlGeometryRefusal: launcher)
    }
    _ = try await history.read()
    let records = try await DiagnosticHistory(url: url, now: { now }).read()
    #expect(records.prefix(2).map(\.controlGeometryRefusal) == [nil, geometry])
    #expect(records.suffix(3).map(\.controlGeometryRefusal?.launcherVisibleWithoutSeparator) == [nil, false, true])

    let data = try Data(contentsOf: url)
    #expect(data.starts(with: original))
    struct PriorEvent: Decodable {
      let operation: DiagnosticHistory.Operation?
      let reason: DiagnosticHistory.Reason?
      let savedLayoutRefusal: DiagnosticHistory.SavedLayoutRefusal?
    }
    let appended = try #require(data.dropFirst(original.count).split(separator: 10).first)
    let priorEvent = try JSONDecoder().decode(PriorEvent.self, from: Data(appended))
    #expect(priorEvent.operation == .savedLayout)
    #expect(priorEvent.reason == .inventoryUnavailable)
    #expect(priorEvent.savedLayoutRefusal == .compactControlGeometry)
  }

  @Test("Rotation expires seven-day-old records and enforces a byte cap")
  func boundsRetention() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("history.jsonl")
    let old = DiagnosticHistory(url: url, now: { now.addingTimeInterval(-8 * 86400) })
    old.record(.lifecycle, outcome: .suspended)
    _ = try await old.read()
    let history = DiagnosticHistory(url: url, maximumBytes: 2048, now: { now })
    for _ in 0..<100 { history.record(.inventory, outcome: .deferred, reason: .scanIncomplete) }
    let events = try await history.read()
    #expect(!events.isEmpty && events.count < 100)
    #expect(events.allSatisfy { $0.timestamp == now })
    #expect(try Data(contentsOf: url).count <= 2048)
  }

  @Test("A valid noncanonical header counts toward the byte cap on append")
  func countsStoredHeaderBytes() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let header = "{\"schemaVersion\":1}" + String(repeating: " ", count: 990) + "\n"
    try Data(header.utf8).write(to: url)
    let history = DiagnosticHistory(url: url, maximumBytes: 1024, now: { now })
    history.record(.display, outcome: .changed)
    let events = try await history.read()
    #expect(events.count == 1)
    #expect(try Data(contentsOf: url).count <= 1024)
    #expect(try await DiagnosticHistory(url: url, maximumBytes: 1024, now: { now }).read() == events)
  }

  @Test("Rolling expiry clears only the expired prefix and leaves the retained body in place on APFS")
  func rollingExpiry() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let header = "{ \"schemaVersion\" : 1 }\n"
    let rows = (0..<2000).map { offset in
      "{\"timestamp\":\(now.timeIntervalSinceReferenceDate + Double(offset)),\"category\":\"display\",\"outcome\":\"changed\"}\n"
    }
    let seed = Data((header + rows.joined()).utf8)
    try seed.write(to: url)
    let supportsCloning = try url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning
    for step in 1...3 {
      let time = now.addingTimeInterval(Double(step) + 86400)
      let history = DiagnosticHistory(url: url, retention: 86400, now: { time })
      history.record(.layout, outcome: .completed)
      let events = try await history.read()
      #expect(events.count == rows.count)
      #expect(events.first?.timestamp == now.addingTimeInterval(Double(step)))
      #expect(events.last?.timestamp == time)
      // Reopen with longer retention so a filtered read cannot hide undeleted records.
      #expect(try await DiagnosticHistory(url: url, now: { time }).read() == events)
      let stored = try Data(contentsOf: url)
      let offset = header.utf8.count + rows.prefix(step).joined().utf8.count
      if supportsCloning == true {
        #expect(stored.dropFirst(offset).starts(with: seed.dropFirst(offset)))
      }
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      #expect(attributes[.posixPermissions] as? Int == 0o600)
      #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["history.jsonl"])
    }

    // At the byte cap, reclaim the padding before evicting any live row.
    let cap = try Data(contentsOf: url).count
    let time = now.addingTimeInterval(86403)
    let full = DiagnosticHistory(url: url, maximumBytes: cap, retention: 86400, now: { time })
    full.record(.layout, outcome: .completed)
    let compacted = try await full.read()
    if supportsCloning == true { #expect(compacted.count == rows.count + 1) }
    #expect(try Data(contentsOf: url).count <= cap)
    #expect(try await DiagnosticHistory(url: url, maximumBytes: cap, now: { time }).read() == compacted)
  }

  @Test("An expired prefix never masks a later expiry after a clock reversal")
  func expiresPrefixAndInterior() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let rows = ([-62, 0, -61] + Array(repeating: -60, count: 1000)).map { offset in
      "{\"timestamp\":\(now.timeIntervalSinceReferenceDate + Double(offset)),\"category\":\"display\",\"outcome\":\"changed\"}"
    }
    try Data((["{\"schemaVersion\":1}"] + rows).joined(separator: "\n").appending("\n").utf8).write(to: url)
    let history = DiagnosticHistory(url: url, retention: 60, now: { now })
    history.record(.layout, outcome: .completed)
    let events = try await history.read()
    #expect(events.count == 1002)
    #expect(try await DiagnosticHistory(url: url, now: { now }).read() == events)
  }

  @Test("Expiry checks all timestamps after a clock change and preserves the cutoff and file order")
  func expiresOutOfOrderRecords() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let rows = [0, -61, -60].map { offset in
      "{\"timestamp\":\(now.timeIntervalSinceReferenceDate + Double(offset)),\"category\":\"display\",\"outcome\":\"changed\"}"
    }
    try Data((["{\"schemaVersion\":1}"] + rows).joined(separator: "\n").appending("\n").utf8).write(to: url)
    let history = DiagnosticHistory(url: url, retention: 60, now: { now })
    history.record(.layout, outcome: .completed)
    let events = try await history.read()
    #expect(events.map(\.timestamp) == [now, now.addingTimeInterval(-60), now])
    // Reopen with a longer retention to check physical removal, not just read filtering.
    #expect(try await DiagnosticHistory(url: url, now: { now }).read() == events)
  }

  @Test("Malformed or newer history remains byte-for-byte intact")
  func preservesUnreadableHistory() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    for data in [Data("broken history".utf8), Data("{\"schemaVersion\":999}\n".utf8),
      Data("{\"schemaVersion\":1}\n{\"timestamp\":0,\"category\":\"inventory\",\"outcome\":\"deferred\",\"bundleIdentifier\":\"Private user title\"}\n".utf8)] {
      try data.write(to: url)
      let history = DiagnosticHistory(url: url, now: { now })
      history.record(.layout, outcome: .completed)
      await #expect(throws: (any Error).self) { try await history.read() }
      #expect(try Data(contentsOf: url) == data)
    }
    let directoryHistory = DiagnosticHistory(url: directory, now: { now })
    directoryHistory.record(.layout, outcome: .completed)
    await #expect(throws: (any Error).self) { try await directoryHistory.read() }
    #expect(FileManager.default.fileExists(atPath: url.path))
  }

  @Test("Oversized existing history is preserved instead of being loaded or truncated")
  func preservesOversizedHistory() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.jsonl")
    let data = Data(repeating: 65, count: 3000)
    try data.write(to: url)
    let history = DiagnosticHistory(url: url, maximumBytes: 2048, now: { now })
    history.record(.layout, outcome: .completed)
    await #expect(throws: (any Error).self) { try await history.read() }
    #expect(try Data(contentsOf: url) == data)
  }

  private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("traynook-history-\(UUID())")
  }
}
