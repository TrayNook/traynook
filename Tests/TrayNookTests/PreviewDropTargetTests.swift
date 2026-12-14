import Foundation
import Testing

@testable import TrayNook

@Suite("List drop insertion geometry")
struct PreviewDropTargetTests {
  private let rows = [
    (key: "a", frame: CGRect(x: 10, y: -14, width: 660, height: 36)),
    (key: "b", frame: CGRect(x: 10, y: 22, width: 660, height: 50)),
    (key: "c", frame: CGRect(x: 10, y: 72, width: 660, height: 36)),
  ]

  @Test("Crossing a row midpoint changes the insertion anchor at every horizontal position")
  func position() {
    for x: CGFloat in [12, 340, 668] {
      for (y, expected) in [(-20.0, "a"), (3, "a"), (4, "b"), (46, "b"), (47, "c"), (89, "c")] {
        #expect(PreviewDropTarget.insertionKey(at: CGPoint(x: x, y: y), items: rows) == expected)
      }
      #expect(PreviewDropTarget.insertionKey(at: CGPoint(x: x, y: 90), items: rows) == nil)
    }
  }

  @Test("Empty sections and unmeasured rows have no insertion anchor")
  func emptySection() {
    #expect(PreviewDropTarget.insertionKey(at: .zero, items: []) == nil)
    #expect(PreviewDropTarget.insertionKey(at: CGPoint(x: 0, y: -10), items: [(key: "pending", frame: .zero)]) == nil)
  }
}
