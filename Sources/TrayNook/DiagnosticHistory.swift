import Darwin
import Foundation
import InventoryIdentityCore
import os

/// Only fixed diagnostic categories and affected bundle identifiers cross this boundary.
final class DiagnosticHistory: @unchecked Sendable {
  enum Category: String, Codable, Sendable {
    case inventory, layout, activation, selectedReturn, lifecycle, display, concealment
  }
  enum Outcome: String, Codable, Sendable {
    case started, completed, deferred, failed, cancelled, suspended, resumed, changed
  }
  enum Operation: String, Codable, Sendable {
    case savedLayout, placement, menuBarOrder, activation
  }
  enum Reason: String, Codable, Sendable {
    case inputNotIdle, inputInterrupted, placementInterrupted, inventoryUnavailable, responseTimedOut
    case permissionDenied, identityChanged, scanIncomplete, budgetExceeded, displayUnavailable, unknown
    case controlPlacementRefused, unsafeConcealment, unsafeControlGeometry, sourceWindowUnavailable
    case returnPositionUnverified
    case userReveal, environmentChange, geometryUnavailable, launcherOffscreen, identityReview, operationFailure
  }
  enum InventoryFailure: String, Codable, Sendable {
    case discoveryDeadline, staleSnapshot, nativeInspectionUnavailable, permissionDenied, scanIncomplete
  }
  enum ConcealmentRefusal: String, Codable, Sendable {
    case unsafeGeometry, baselineUnavailable, sourcesUnavailable, invalidSources
    case windowSetChanged, ownerChanged, visibilityChanged, geometryChanged
  }
  struct ConcealmentGeometry: Codable, Equatable, Sendable {
    enum Change: String, Codable, Sendable { case horizontal, otherGeometry, identityOrVisibility }
    let change: Change
    let changedWindows: Int
    let includesOnscreen: Bool
    let controlCenterOnly: Bool
    let exceedsOnePoint: Bool
  }
  enum NativeInspectionRefusal: String, Codable, Sendable {
    case operationState, environmentChanged, metadataUnavailable
    case windowMissing, windowAmbiguous, ownerChanged, visibilityChanged
  }
  enum NativeVisibilityChange: String, Codable, Sendable {
    case becameOnscreen, becameOffscreen
  }
  struct NativeInspectionFailure: Error, Equatable {
    let refusal: NativeInspectionRefusal
    let bundleIdentifier: String?
    let visibilityChange: NativeVisibilityChange?

    init(_ refusal: NativeInspectionRefusal) {
      self.refusal = refusal
      bundleIdentifier = nil
      visibilityChange = nil
    }

    init(visibilityChange: NativeVisibilityChange, bundleIdentifier: String?) {
      refusal = .visibilityChanged
      self.bundleIdentifier = bundleIdentifier
      self.visibilityChange = visibilityChange
    }
  }
  enum SelectedReturnRefusal: String, Codable, Sendable {
    case operationState, windowBindings, controlGeometry, sourceWindowState, selectedAccessibility
    case nativeStateChanged, returnAnchor, targetedMove, returnPosition
  }
  enum ActivationRefusal: String, Codable, Sendable {
    case previousReturn, readiness, preparation, delivery, response, selectedReturn
  }
  enum SavedLayoutRefusal: String, Codable, Sendable {
    case initialNativeInventory, fallbackNativeInventory, compactControlGeometry
    case controlPlacement, repositionedNativeInventory
    case operationInventory, sourcePlacement, finalConcealment
  }
  struct ControlGeometryRefusal: Codable, Equatable, Sendable {
    enum Control: String, Codable, Sendable { case launcher, separator }
    enum Check: String, Codable, Sendable {
      case appKitWindowUnavailable, displayRowsUnavailable, nativeWindowUnbound, buttonFrameInvalid
      case homeOffscreen, mirrorUnavailable, mirrorAmbiguous, outsideSafeArea
    }

    let check: Check
    let control: Control?
    var launcherVisibleWithoutSeparator: Bool?

    init(check: Check, control: Control? = nil) {
      self.check = check
      self.control = control
    }
  }

  struct SavedLayoutFailure {
    let stage: SavedLayoutRefusal
    let controlGeometry: ControlGeometryRefusal?

    init(_ stage: SavedLayoutRefusal, controlGeometry: ControlGeometryRefusal? = nil) {
      self.stage = stage
      self.controlGeometry = controlGeometry
    }
  }
  enum StorageError: Error { case unavailable, malformed, newerSchema, oversized }

  struct Event: Codable, Equatable, Sendable {
    let timestamp: Date
    let category: Category
    let outcome: Outcome
    let build: Int?
    let reason: Reason?
    let operation: Operation?
    let bundleIdentifier: String?
    let operationID: UUID?
    let metrics: ScanMetrics?
    let protectedTimeouts: Bool?
    let scanAgeMilliseconds: Double?
    let inventoryFailure: InventoryFailure?
    let concealmentRefusal: ConcealmentRefusal?
    let concealmentGeometry: ConcealmentGeometry?
    let nativeInspectionRefusal: NativeInspectionRefusal?
    let nativeVisibilityChange: NativeVisibilityChange?
    let selectedReturnRefusal: SelectedReturnRefusal?
    let savedLayoutRefusal: SavedLayoutRefusal?
    let controlGeometryRefusal: ControlGeometryRefusal?
    let activationRefusal: ActivationRefusal?
  }

  private static let reportRefusals = CommandLine.arguments.contains("--report-refusals")

  static let shared: DiagnosticHistory = {
    // Unit tests and unbundled tools must not write the user's application history.
    guard !CommandLine.arguments.contains("--smoke-test"), !CommandLine.arguments.contains("--diagnose"),
      Bundle.main.bundleURL.pathExtension == "app", let bundle = Bundle.main.bundleIdentifier,
      ["io.github.mahenzon.TrayNook", "io.github.mahenzon.TrayNook.dev"].contains(bundle) else {
      return DiagnosticHistory(url: nil)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let limits = DiagnosticHistory.limits(for: bundle,
      extendedLocally: UserDefaults.standard.bool(forKey: "ExtendedLocalDiagnosticHistory"))
    return DiagnosticHistory(url: support.appendingPathComponent(bundle)
      .appendingPathComponent("diagnostic-history.jsonl"), maximumBytes: limits.maximumBytes,
      retention: limits.retention)
  }()

  static func limits(for bundleIdentifier: String, extendedLocally: Bool)
    -> (maximumBytes: Int, retention: TimeInterval) {
    let extended = bundleIdentifier == "io.github.mahenzon.TrayNook.dev" && extendedLocally
    return (extended ? 32 * 1_048_576 : 1_048_576, TimeInterval(extended ? 30 : 7) * 86400)
  }

  let url: URL?
  private let maximumBytes: Int
  private let retention: TimeInterval
  private let now: @Sendable () -> Date
  private let queue = DispatchQueue(label: "io.github.mahenzon.TrayNook.diagnostic-history", qos: .utility)
  private var loaded = false
  private var failure: StorageError?
  // Rotation needs timestamps and the original JSON, never a second, decoded
  // copy of the entire history (including every scan's failure details).
  private var records: [(timestamp: Date, line: Data)] = []
  private var oldestTimestamp = Date.distantFuture
  private var byteCount = 0
  private var headerByteCount = 0
  private static let header = Data("{\"schemaVersion\":1}\n".utf8)
  private static let log = Logger(subsystem: "io.github.mahenzon.TrayNook", category: "diagnostic-history")

  init(url: URL?, maximumBytes: Int = 1_048_576, retention: TimeInterval = 7 * 86400,
    now: @escaping @Sendable () -> Date = { Date() }) {
    precondition(maximumBytes >= 1024 && maximumBytes <= 32 * 1_048_576)
    precondition(retention > 0 && retention <= 30 * 86400)
    self.url = url
    self.maximumBytes = maximumBytes
    self.retention = retention
    self.now = now
  }

  func record(_ category: Category, outcome: Outcome, reason: Reason? = nil, operation: Operation? = nil,
    bundleIdentifier: String? = nil, operationID: UUID? = nil, metrics: ScanMetrics? = nil,
    scanAgeMilliseconds: Double? = nil, protectedTimeouts: Bool? = nil, inventoryFailure: InventoryFailure? = nil,
    concealmentRefusal: ConcealmentRefusal? = nil, concealmentGeometry: ConcealmentGeometry? = nil,
    nativeInspectionFailure: NativeInspectionFailure? = nil,
    selectedReturnRefusal: SelectedReturnRefusal? = nil, savedLayoutRefusal: SavedLayoutRefusal? = nil,
    controlGeometryRefusal: ControlGeometryRefusal? = nil, activationRefusal: ActivationRefusal? = nil,
    build: Int? = nil) {
    // Disposable bundles have no history file. Report only fixed categories
    // to the invoking check, without identifiers, window data or labels.
    if Self.reportRefusals, outcome == .failed || outcome == .deferred {
      let fields = [category.rawValue, outcome.rawValue, reason?.rawValue, activationRefusal?.rawValue,
        selectedReturnRefusal?.rawValue, savedLayoutRefusal?.rawValue, inventoryFailure?.rawValue,
        nativeInspectionFailure?.refusal.rawValue, concealmentRefusal?.rawValue]
      let summary = fields.compactMap { $0 }.joined(separator: " ")
      FileHandle.standardError.write(Data("TrayNook check: \(summary)\n".utf8))
    }
    guard url != nil else { return }
    let event = Event(timestamp: now(), category: category, outcome: outcome, build: build,
      reason: reason, operation: operation,
      bundleIdentifier: Self.bundleIdentifier(nativeInspectionFailure?.bundleIdentifier ?? bundleIdentifier),
      operationID: operationID,
      metrics: metrics.map(Self.sanitized), protectedTimeouts: protectedTimeouts,
      scanAgeMilliseconds: scanAgeMilliseconds.flatMap {
        $0.isFinite && $0 >= 0 ? $0 : nil
      }, inventoryFailure: inventoryFailure, concealmentRefusal: concealmentRefusal,
      concealmentGeometry: concealmentGeometry,
      nativeInspectionRefusal: nativeInspectionFailure?.refusal,
      nativeVisibilityChange: nativeInspectionFailure?.visibilityChange,
      selectedReturnRefusal: selectedReturnRefusal,
      savedLayoutRefusal: savedLayoutRefusal, controlGeometryRefusal: controlGeometryRefusal,
      activationRefusal: activationRefusal)
    queue.async { self.append(event) }
  }

  func recordAppExit(build: Int?) {
    guard url != nil else { return }
    record(.lifecycle, outcome: .completed, build: build)
    // The process can exit as soon as the delegate returns. Give pending writes
    // a bounded chance to finish even if the history file is slow to open.
    let drained = DispatchWorkItem {}
    queue.async(execute: drained)
    _ = drained.wait(timeout: .now() + .milliseconds(250))
  }

  /// Reading waits for preceding writes and never changes the stored file.
  func read() async throws -> [Event] {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        self.load()
        continuation.resume(with: Result {
          if let failure = self.failure { throw failure }
          let cutoff = self.now().addingTimeInterval(-self.retention)
          let decoder = JSONDecoder()
          return try self.records.compactMap {
            $0.timestamp >= cutoff ? try decoder.decode(Event.self, from: $0.line) : nil
          }
        })
      }
    }
  }

  private func load() {
    guard !loaded else { return }
    loaded = true
    guard let url else { return }
    do {
      let attributes: [FileAttributeKey: Any]
      do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
      catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
      guard attributes[.type] as? FileAttributeType == .typeRegular else { throw StorageError.unavailable }
      guard let size = attributes[.size] as? NSNumber, size.intValue <= maximumBytes else {
        throw StorageError.oversized
      }
      let data = try Data(contentsOf: url)
      guard data.count <= maximumBytes else { throw StorageError.oversized }
      guard data.last == 10, let headerEnd = data.firstIndex(of: 10) else { throw StorageError.malformed }
      struct Header: Decodable { let schemaVersion: Int }
      let decoder = JSONDecoder()
      let header = try decoder.decode(Header.self, from: data[..<headerEnd])
      guard header.schemaVersion == 1 else { throw StorageError.newerSchema }
      headerByteCount = headerEnd + 1
      var start = headerByteCount
      while let end = data[start...].firstIndex(of: 10) {
        let line = data[start...end]
        let event = try decoder.decode(Event.self, from: line)
        guard event.timestamp.timeIntervalSince1970.isFinite,
          event.bundleIdentifier == Self.bundleIdentifier(event.bundleIdentifier),
          event.metrics == event.metrics.map(Self.sanitized),
          event.scanAgeMilliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true else { throw StorageError.malformed }
        start = end + 1
        records.append((event.timestamp, line))
        oldestTimestamp = min(oldestTimestamp, event.timestamp)
      }
      byteCount = data.count
    } catch { setFailure(error) }
  }

  private func append(_ event: Event) {
    load()
    guard failure == nil, let url else { return }
    do {
      var line = try JSONEncoder().encode(event); line.append(10)
      guard line.count + Self.header.count <= maximumBytes else { return }
      let cutoff = now().addingTimeInterval(-retention)
      // Use the actual loaded byte count (including the original header). A clock
      // adjustment can put the oldest event anywhere in append order.
      let fits = byteCount + line.count <= maximumBytes
      if oldestTimestamp < cutoff, fits, try appendReplacingExpiredPrefix(line, at: url, cutoff: cutoff) {
        byteCount += line.count
      } else if oldestTimestamp < cutoff || !fits
        || !FileManager.default.fileExists(atPath: url.path) {
        records.removeAll { $0.timestamp < cutoff }
        var size = Self.header.count + line.count + records.reduce(0) { $0 + $1.line.count }
        if size > maximumBytes {
          // Leave headroom and discard the prefix in one move.
          let target = max(maximumBytes / 2, Self.header.count + line.count)
          var discard = 0
          while size > target {
            size -= records[discard].line.count
            discard += 1
          }
          records.removeFirst(discard)
        }
        var data = Self.header
        data.reserveCapacity(size)
        oldestTimestamp = .distantFuture
        for record in records {
          data.append(record.line)
          oldestTimestamp = min(oldestTimestamp, record.timestamp)
        }
        data.append(line)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        headerByteCount = Self.header.count
        byteCount = data.count
        // Release the previous backing buffer, including the evicted prefix.
        var start = headerByteCount
        for index in records.indices {
          let end = start + records[index].line.count
          records[index].line = data[start..<end]
          start = end
        }
      } else {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        byteCount += line.count
      }
      records.append((event.timestamp, line))
      oldestTimestamp = min(oldestTimestamp, event.timestamp)
    } catch { setFailure(error) }
  }

  /// On a rolling history even one expired event would rewrite megabytes per append.
  /// In a copy-on-write clone, extend the JSON header with spaces through the
  /// expired prefix, keeping its final newline and the surviving rows at their offsets.
  private func appendReplacingExpiredPrefix(_ line: Data, at url: URL, cutoff: Date) throws -> Bool {
    let count = records.prefix { $0.timestamp < cutoff }.count
    let length = records.prefix(count).reduce(0) { $0 + $1.line.count }
    // Compact normally on a large gap, a clock reversal, or a volume without clones.
    guard byteCount >= 64 * 1024, length > 0, headerByteCount + length <= 64 * 1024,
      let oldest = records.dropFirst(count).lazy.map({ $0.timestamp }).min(),
      oldest >= cutoff else { return false }

    let staged = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
    guard clonefile(url.path, staged.path, UInt32(CLONE_NOFOLLOW)) == 0 else { return false }
    defer { try? FileManager.default.removeItem(at: staged) }
    let attributes = try FileManager.default.attributesOfItem(atPath: staged.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      attributes[.size] as? Int == byteCount else { throw StorageError.unavailable }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
    let handle = try FileHandle(forWritingTo: staged)
    try handle.seek(toOffset: UInt64(headerByteCount - 1))
    try handle.write(contentsOf: Data(repeating: 0x20, count: length))
    try handle.seekToEnd()
    try handle.write(contentsOf: line)
    try handle.close()
    guard rename(staged.path, url.path) == 0 else { throw StorageError.unavailable }

    records.removeFirst(count)
    oldestTimestamp = oldest
    headerByteCount += length
    return true
  }

  private func setFailure(_ error: Error) {
    records.removeAll()
    failure = error as? StorageError ?? .unavailable
    // Never print filesystem errors: a path or localized description may contain user text.
    Self.log.error("Local diagnostic history recording stopped; readback reports the storage failure.")
  }

  private static func bundleIdentifier(_ value: String?) -> String? {
    guard let value, value.count <= 255, value.contains("."),
      value.unicodeScalars.allSatisfy({
        (65...90).contains($0.value) || (97...122).contains($0.value)
          || (48...57).contains($0.value) || $0 == "." || $0 == "-"
      }) else { return nil }
    return value
  }

  private static func sanitized(_ metrics: ScanMetrics) -> ScanMetrics {
    func duration(_ value: Double) -> Double { value.isFinite && value >= 0 ? value : 0 }
    return ScanMetrics(durationMilliseconds: duration(metrics.durationMilliseconds),
      inspectedApplicationCount: max(0, metrics.inspectedApplicationCount), sourceItemCount: max(0, metrics.sourceItemCount),
      incompleteApplicationCount: max(0, metrics.incompleteApplicationCount),
      cannotCompleteApplicationCount: max(0, metrics.cannotCompleteApplicationCount),
      maximumApplicationScanMilliseconds: duration(metrics.maximumApplicationScanMilliseconds),
      messagingTimeoutMilliseconds: duration(metrics.messagingTimeoutMilliseconds),
      firstFailures: metrics.firstFailures.prefix(AccessibilityInventoryTuning.maximumDiagnosticFailures).map {
        AccessibilityScanFailure(processIdentifier: max(0, $0.processIdentifier),
          bundleIdentifier: bundleIdentifier($0.bundleIdentifier), operation: $0.operation, errorCode: $0.errorCode,
          elapsedMilliseconds: duration($0.elapsedMilliseconds), budgetExceeded: $0.budgetExceeded)
      }, budgetExceeded: metrics.budgetExceeded)
  }
}
