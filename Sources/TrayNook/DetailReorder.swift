import AppKit
import SwiftUI

@MainActor
final class DetailReorderPointer: ObservableObject {
  @Published var offset: CGFloat = 0
}

/// Pointer movement stays local to the floating row; a lane changes only at row boundaries.
@MainActor
final class DetailReorderSession: ObservableObject {
  @Published private(set) var key: String?
  @Published private(set) var order: [String]?
  let pointer = DetailReorderPointer()
  private let edgeScroll = PreviewEdgeScroll()
  private var initialY: CGFloat?
  private var original: SavedLayout?
  private var startLane: [String] = []
  private var startIndex = 0
  private var currentIndex = 0
  private var heights: [CGFloat] = []
  private var commit: (([String]) -> Void)?

  func begin(_ key: String, layout: SavedLayout, lane: [SavedItem], rowHeights: [String: CGFloat],
    rowSpacing: CGFloat, commit: @escaping ([String]) -> Void) -> Bool {
    guard self.key == nil, let index = lane.firstIndex(where: { $0.id == key }) else { return false }
    original = layout
    startLane = lane.map(\.id)
    startIndex = index
    currentIndex = index
    heights = lane.map { (rowHeights[$0.id] ?? 44) + rowSpacing }
    self.commit = commit
    order = startLane
    self.key = key
    return true
  }

  func track(surface: NSView?, translation: CGFloat) {
    guard let surface, let window = surface.window else { update(translation: translation); return }
    let location = surface.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
    if initialY == nil {
      let start = location.y - translation
      initialY = start
      edgeScroll.start(surface: surface) { [weak self] point in self?.update(translation: point.y - start) }
    }
    if let initialY { update(translation: location.y - initialY) }
  }

  func update(translation: CGFloat) {
    guard let key else { return }
    let step = translation > 0 ? 1 : -1
    var desired = startIndex
    var passed: CGFloat = 0
    while heights.indices.contains(desired + step) {
      let height = heights[desired + step]
      guard abs(translation) > passed + height / 2 else { break }
      passed += height
      desired += step
    }
    let offset = translation - CGFloat(step) * passed
    if pointer.offset != offset { pointer.offset = offset }
    guard desired != currentIndex else { return }
    currentIndex = desired
    var keys = startLane
    keys.remove(at: startIndex)
    keys.insert(key, at: desired)
    order = keys
  }

  func finish(currentLayout: SavedLayout) {
    let keys = order
    let commit = self.commit
    let changed = currentLayout == original && keys != startLane
    cancel()
    if changed, let keys { commit?(keys) }
  }

  func cancel() {
    edgeScroll.stop()
    initialY = nil
    guard key != nil else { return }
    key = nil
    order = nil
    heights = []
    original = nil
    startLane = []
    commit = nil
    pointer.offset = 0
  }
}

struct DetailReorderRow: ViewModifier {
  private static let resting = DetailReorderPointer()
  @ObservedObject private var pointer: DetailReorderPointer
  private let dragged: Bool

  init(pointer: DetailReorderPointer, dragged: Bool) {
    // Keep the gesture's view identity stable, but subscribe only the floating row.
    self.pointer = dragged ? pointer : Self.resting
    self.dragged = dragged
  }

  func body(content: Content) -> some View {
    content
      .offset(y: pointer.offset)
      .zIndex(dragged ? 1 : 0)
      .transaction { if dragged { $0.animation = nil } }
  }
}
