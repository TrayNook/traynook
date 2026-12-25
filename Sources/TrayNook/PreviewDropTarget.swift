import Foundation

enum PreviewDropTarget {
  /// In a vertical list the pointer can cross the entire label without changing order.
  static func insertionKey(at point: CGPoint, items: some Sequence<(key: String, frame: CGRect)>) -> String? {
    items.first { _, frame in
      !frame.isInfinite && !frame.isEmpty && point.y < frame.midY
    }?.key
  }
}
