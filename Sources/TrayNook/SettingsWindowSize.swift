import AppKit
import SwiftUI

/// The scroll document can be shorter or taller than its viewport. Measure both
/// so the natural height includes the actual header, footer and recovery notices.
struct SettingsHeight: PreferenceKey, Equatable {
  var root: CGFloat = 0
  var viewport: CGFloat = 0
  var document: CGFloat = 0
  var transient: CGFloat = 0
  var dragging = false

  static let defaultValue = SettingsHeight()
  static func reduce(value: inout Self, nextValue: () -> Self) {
    let next = nextValue()
    value.root = max(value.root, next.root)
    value.viewport = max(value.viewport, next.viewport)
    value.document = max(value.document, next.document)
    value.transient = max(value.transient, next.transient)
    value.dragging = value.dragging || next.dragging
  }

  var preferred: CGFloat? {
    guard !dragging, root > 0, viewport > 0, document > 0 else { return nil }
    return ceil(root - viewport + document - transient)
  }
}

struct SettingsScrollView<Content: View>: View {
  @ViewBuilder let content: () -> Content

  var body: some View {
    ScrollView {
      content()
        .frame(maxWidth: .infinity)
        .background(GeometryReader { proxy in
          Color.clear.preference(key: SettingsHeight.self, value: SettingsHeight(document: proxy.size.height))
        })
    }
    .background(GeometryReader { proxy in
      Color.clear.preference(key: SettingsHeight.self, value: SettingsHeight(viewport: proxy.size.height))
    })
  }
}

@MainActor
final class SettingsWindowSize {
  static let minimumHeight: CGFloat = 380
  private weak var window: NSWindow?
  private var lastHeight: CGFloat?
  private var animationTarget: CGRect?
  private var pendingHeight: CGFloat?
  private var pending: Task<Void, Never>?

  init(window: NSWindow) { self.window = window }

  /// Frame autosave recalls an absolute desktop position, including the old display.
  /// Respect that position only when it belongs to the display used to open Settings.
  func prepareToShow(on screen: NSScreen) {
    guard let window, !window.styleMask.contains(.fullScreen), !window.inLiveResize else { return }
    let current = window.frame
    let chrome = current.height - window.contentRect(forFrameRect: current).height
    let target = Self.openingFrame(current, content: lastHeight ?? (current.height - chrome),
      chrome: chrome, visible: screen.visibleFrame)
    if current != target { window.setFrame(target, display: false) }
  }

  static func openingFrame(_ current: CGRect, content: CGFloat, chrome: CGFloat, visible: CGRect) -> CGRect {
    var frame = fittedFrame(current, content: content, chrome: chrome, visible: visible)
    frame.size.width = min(current.width, visible.width)
    if visible.contains(CGPoint(x: current.midX, y: current.midY)) {
      frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
    } else {
      frame.origin.x = (visible.midX - frame.width / 2).rounded()
      frame.origin.y = (visible.midY - frame.height / 2).rounded()
    }
    return frame
  }

  func update(_ measurement: SettingsHeight) {
    // The viewport changes on every animation frame, but its natural height stays the same.
    let target = measurement.preferred
    guard target != pendingHeight else { return }
    if pendingHeight == nil, target == lastHeight { return }
    pending?.cancel()
    pendingHeight = nil
    guard let height = target, height != lastHeight else { return }
    pendingHeight = height
    // Coalesce SwiftUI's measurements within the current layout pass.
    pending = Task { [weak self] in
      await Task.yield()
      // AppKit sets inLiveResize for its own animations as well as manual resizes.
      // Wait only for a person's drag. A second tab click should retarget immediately.
      while self?.animationTarget == nil && self?.window?.inLiveResize == true {
        do { try await Task.sleep(for: .milliseconds(40)) }
        catch { return }
      }
      guard !Task.isCancelled, let self else { return }
      pendingHeight = nil
      guard let window, let screen = window.screen,
        !window.styleMask.contains(.fullScreen) else { return }
      let firstFit = lastHeight == nil
      lastHeight = height
      let chrome = window.frame.height - window.contentRect(forFrameRect: window.frame).height
      let frame = Self.fittedFrame(window.frame, content: height, chrome: chrome, visible: screen.visibleFrame)
      if let animationTarget {
        guard abs(frame.height - animationTarget.height) > 1 else { return }
      } else if abs(frame.height - window.frame.height) < 1 { return }
      if firstFit || !window.isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        animationTarget = nil
        window.setFrame(frame, display: true)
      } else {
        animationTarget = frame
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.18
          context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
          window.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self] in
          Task { @MainActor in
            if self?.animationTarget == frame { self?.animationTarget = nil }
          }
        }
      }
    }
  }

  static func fittedFrame(_ current: CGRect, content: CGFloat, chrome: CGFloat, visible: CGRect) -> CGRect {
    let bounds = visible.insetBy(dx: 0, dy: 12)
    var frame = current
    frame.size.height = min(bounds.height, max(minimumHeight, content) + chrome)
    frame.origin.y = max(bounds.minY, min(current.maxY, bounds.maxY) - frame.height)
    return frame
  }
}
