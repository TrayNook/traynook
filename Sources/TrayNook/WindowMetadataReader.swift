import CoreGraphics
import Foundation
import InventoryIdentityCore

struct WindowMetadata: Equatable, Sendable {
  let id: UInt32
  let pid: Int32
  let frame: CGRect
  let isVisible: Bool

  static func read(ids: [UInt32]) -> [WindowMetadata] {
    decode(descriptions(ids: ids), requestedIDs: Set(ids))
  }

  /// Window IDs are raw values in a CFArray with no object callbacks, not NSNumbers.
  static func descriptions(ids: [UInt32]) -> [NSDictionary] {
    guard !ids.isEmpty else { return [] }
    var values = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
    guard let array = values.withUnsafeMutableBufferPointer({ values in
      CFArrayCreate(kCFAllocatorDefault, values.baseAddress, values.count, nil)
    }) else { return [] }
    return CGWindowListCreateDescriptionFromArray(array) as? [NSDictionary] ?? []
  }

  static func decode(_ dictionaries: [NSDictionary], requestedIDs: Set<UInt32>) -> [WindowMetadata] {
    dictionaries.compactMap { item in
      guard let id = item.windowID, requestedIDs.contains(id),
        let pid = item.windowPID, let visible = item.windowIsOnscreen,
        let frame = item.windowBounds, ItemFrame(frame).isUsable else { return nil }
      return WindowMetadata(id: id, pid: pid, frame: frame, isVisible: visible)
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
    let continuation: CheckedContinuation<Output?, Never>
  }
  private let queue: DispatchQueue
  private let load: Load
  private let timeout: Duration
  // There is only one possible recipient, even while an obsolete load is blocked.
  private var latest: Request?
  private var loading = false
  private var stopped = false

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
        cancelAll()
        latest = Request(id: id, input: input, deadline: deadline,
          deadlineTask: deadlineTask, continuation: continuation)
        if !loading { startLatest() }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancel(id) }
    }
    return Task.isCancelled ? nil : result
  }

  func cancelAll() {
    latest?.deadlineTask.cancel()
    latest?.continuation.resume(returning: nil)
    latest = nil
  }

  func shutdown() {
    stopped = true
    cancelAll()
  }

  private func cancel(_ id: UUID) {
    if latest?.id == id { cancelAll() }
  }

  private func startLatest() {
    guard let request = latest else { return }
    guard ContinuousClock.now < request.deadline else { cancelAll(); return }
    loading = true
    let id = request.id
    queue.async { [weak self, input = request.input, load] in
      let result = autoreleasepool { load(input) }
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.loading = false
        guard let recipient = self.latest, recipient.id == id else { self.startLatest(); return }
        self.latest = nil
        recipient.deadlineTask.cancel()
        recipient.continuation.resume(returning: ContinuousClock.now < recipient.deadline ? result : nil)
      }
    }
  }
}
