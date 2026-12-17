import CoreGraphics
import Foundation

struct WindowMetadata: Equatable, Sendable {
  let id: UInt32
  let pid: Int32
  let frame: CGRect
  let isVisible: Bool

  /// Window IDs are raw values in a CFArray with no object callbacks, not NSNumbers.
  static func read(ids: [UInt32]) -> [WindowMetadata] {
    guard !ids.isEmpty else { return [] }
    var values = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
    guard let array = values.withUnsafeMutableBufferPointer({ values in
      CFArrayCreate(kCFAllocatorDefault, values.baseAddress, values.count, nil)
    }) else { return [] }
    let dictionaries = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]] ?? []
    return decode(dictionaries, requestedIDs: Set(ids))
  }

  static func decode(_ dictionaries: [[String: Any]], requestedIDs: Set<UInt32>) -> [WindowMetadata] {
    dictionaries.compactMap { item in
      guard let id = item[kCGWindowNumber as String] as? UInt32, requestedIDs.contains(id),
        let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
        let bounds = item[kCGWindowBounds as String] as? [String: Any],
        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
        frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
        frame.width > 0, frame.height > 0 else { return nil }
      return WindowMetadata(id: id, pid: pid, frame: frame,
        isVisible: item[kCGWindowIsOnscreen as String] as? Bool == true)
    }
  }
}

typealias WindowMetadataReader = LatestRead<[UInt32], [WindowMetadata]>

extension LatestRead where Input == [UInt32], Output == [WindowMetadata] {
  static var defaultReadTimeout: Duration { .seconds(1) }

  convenience init(timeout: Duration = defaultReadTimeout, load: @escaping Load = WindowMetadata.read) {
    self.init(label: "TrayNook.WindowMetadata", timeout: timeout, load: load)
  }
}

/// One blocking query runs on a serial queue; only the newest pending request survives.
@MainActor
final class LatestRead<Input: Sendable, Output: Sendable> {
  typealias Load = @Sendable (Input) -> Output
  private struct Request {
    let id: UUID
    let input: Input
    let deadline: ContinuousClock.Instant
    let deadlineTask: Task<Void, Never>
    var continuation: CheckedContinuation<Output?, Never>?
  }
  private let queue: DispatchQueue
  private let load: Load
  private let timeout: Duration
  private var active: Request?
  private var pending: Request?
  private var stopped = false
  private var latestRequestID: UUID?

  init(label: String, timeout: Duration, qos: DispatchQoS = .utility, load: @escaping Load) {
    queue = DispatchQueue(label: label, qos: qos)
    self.timeout = timeout
    self.load = load
  }

  func read(_ input: Input, until limit: ContinuousClock.Instant? = nil) async -> Output? {
    let id = UUID()
    let result: Output? = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !stopped, !Task.isCancelled else { continuation.resume(returning: nil); return }
        let defaultDeadline = ContinuousClock.now.advanced(by: timeout)
        let deadline = min(limit ?? defaultDeadline, defaultDeadline)
        let deadlineTask = Task { [weak self] in
          do { try await ContinuousClock().sleep(until: deadline) }
          catch { return }
          self?.cancel(id)
        }
        let request = Request(id: id, input: input, deadline: deadline,
          deadlineTask: deadlineTask, continuation: continuation)
        latestRequestID = id
        if active == nil { start(request) }
        else {
          pending?.deadlineTask.cancel()
          pending?.continuation?.resume(returning: nil)
          pending = request
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancel(id) }
    }
    return Task.isCancelled ? nil : result
  }

  func cancelAll() {
    latestRequestID = nil
    active?.deadlineTask.cancel()
    active?.continuation?.resume(returning: nil)
    active?.continuation = nil
    pending?.deadlineTask.cancel()
    pending?.continuation?.resume(returning: nil)
    pending = nil
  }

  func shutdown() {
    stopped = true
    cancelAll()
  }

  private func cancel(_ id: UUID) {
    if active?.id == id {
      active?.deadlineTask.cancel()
      active?.continuation?.resume(returning: nil)
      active?.continuation = nil
    }
    if pending?.id == id {
      pending?.deadlineTask.cancel()
      pending?.continuation?.resume(returning: nil)
      pending = nil
    }
  }

  private func start(_ request: Request) {
    guard ContinuousClock.now < request.deadline else {
      request.deadlineTask.cancel()
      request.continuation?.resume(returning: nil)
      return
    }
    active = request
    let id = request.id
    let input = request.input
    let load = load
    queue.async { [weak self] in
      let result = autoreleasepool { load(input) }
      Task { @MainActor [weak self] in self?.finish(id, result: result) }
    }
  }

  private func finish(_ id: UUID, result: Output) {
    guard active?.id == id else { return }
    active?.deadlineTask.cancel()
    let fresh = active.map { ContinuousClock.now < $0.deadline } == true
    active?.continuation?.resume(returning: !stopped && latestRequestID == id && fresh ? result : nil)
    active = nil
    guard !stopped, let next = pending else { return }
    pending = nil
    start(next)
  }
}
