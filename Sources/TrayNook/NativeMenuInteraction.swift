import AppKit
import ApplicationServices
import Foundation
import InventoryIdentityCore

/// Watches one native interaction through menu events and transient windows.
@MainActor
final class NativeMenuInteraction {
  private let processIdentifier: Int32
  private let ownerApplication: NSRunningApplication?
  private var dismissalState: DismissalState
  private var registration: Registration?
  private var openMenus: [AXUIElement] = []
  private var cancelled = false
  var observedInterface: Bool { dismissalState.observedInterface }

  // The AX handles have a single owner at each stage. Register on a worker,
  // attach and detach on the main run loop, then unregister on a worker.
  private struct Registration: @unchecked Sendable {
    let observer: AXObserver
    let application: AXUIElement
    let notifications: [CFString]

    func remove() {
      for name in notifications { AXObserverRemoveNotification(observer, application, name) }
    }
  }

  /// Finish registration before clicking so even a short-lived menu is observed.
  init?(processIdentifier: Int32) async {
    guard processIdentifier > 0 else { return nil }
    self.processIdentifier = processIdentifier
    ownerApplication = NSRunningApplication(processIdentifier: processIdentifier)
    let baseline = await Self.readWindows(of: processIdentifier, rows: Self.menuBarRows())
    dismissalState = DismissalState(windowsBefore: baseline?.visibleIDs)
    guard !Task.isCancelled else { return }
    let application = AXUIElementCreateApplication(processIdentifier)
    guard AXUIElementSetMessagingTimeout(application, 0.2) == .success else { return }
    var created: AXObserver?
    let result = AXObserverCreate(processIdentifier, { _, element, notification, context in
      guard let context else { return }
      let interaction = Unmanaged<NativeMenuInteraction>.fromOpaque(context).takeUnretainedValue()
      // This source is installed only on the main run loop.
      MainActor.assumeIsolated {
        interaction.receive(element, notification: notification)
      }
    }, &created)
    guard result == .success, let created else { return }
    let registration = Registration(observer: created, application: application,
      notifications: [kAXMenuOpenedNotification as CFString, kAXMenuClosedNotification as CFString])
    guard await Self.register(registration, for: self) else { return }
    self.registration = registration
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    if Task.isCancelled { cancel() }
  }

  private nonisolated static func register(_ registration: Registration,
    for interaction: NativeMenuInteraction) async -> Bool {
    for (index, name) in registration.notifications.enumerated() {
      guard !Task.isCancelled, AXObserverAddNotification(registration.observer, registration.application, name,
        Unmanaged.passUnretained(interaction).toOpaque()) == .success else {
        for registered in registration.notifications.prefix(index) {
          AXObserverRemoveNotification(registration.observer, registration.application, registered)
        }
        return false
      }
    }
    return true
  }

  /// True requires observed menu/window dismissal, never merely an elapsed timeout.
  func waitForDismissal(retainingObservationOnTimeout: Bool = false) async -> Bool {
    defer { if !retainingObservationOnTimeout || Task.isCancelled { cancel() } }
    let started = ContinuousClock.now
    while !cancelled && !Task.isCancelled {
      if await dismissalObserved() { return true }
      // The caller transfers this observer to a background watcher after timeout.
      if Self.shouldTransferObservation(elapsed: started.duration(to: .now),
        observed: observedInterface, retaining: retainingObservationOnTimeout) { return false }
      do { try await Task.sleep(for: .milliseconds(50)) }
      catch { cancel(); return false }
    }
    cancel()
    return false
  }

  static func shouldTransferObservation(elapsed: Duration, observed: Bool, retaining: Bool) -> Bool {
    // The production watcher owns long-lived menus. Standalone callers wait for a real close.
    elapsed >= (observed && !retaining ? .seconds(60) : .milliseconds(1500))
  }

  func dismissalObserved() async -> Bool {
    guard !cancelled else { return false }
    let snapshot = await Self.readWindows(of: processIdentifier, rows: Self.menuBarRows())
    guard !cancelled, !Task.isCancelled else { return false }
    return dismissalState.dismissed(currentWindows: snapshot?.visibleIDs,
      candidatePanels: snapshot?.panelIDs, candidateNormalWindows: snapshot?.normalWindowIDs ?? [],
      ownerTerminated: ownerApplication?.isTerminated == true, at: .now)
  }

  func cancel() {
    cancelled = true
    removeMenuObserver()
    openMenus.removeAll()
  }

  private func removeMenuObserver() {
    guard let registration else { return }
    self.registration = nil
    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
    // Keep the callback context alive until AX has dropped both notifications.
    Task.detached(priority: .utility) { [self] in
      withExtendedLifetime(self) { registration.remove() }
    }
  }

  private static func menuBarRows() -> [CGRect] {
    NSScreen.screens.compactMap { screen -> CGRect? in
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
        let bounds = DisplayGeometry.bounds(of: id) else { return nil }
      return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width,
        height: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top))
    }
  }

  private nonisolated static func readWindows(of pid: Int32, rows: [CGRect]) async -> WindowSnapshot? {
    guard !Task.isCancelled else { return nil }
    return snapshot(of: pid, rows: rows)
  }

  private nonisolated static func snapshot(of pid: Int32, rows: [CGRect]) -> WindowSnapshot? {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
    return windowSnapshot(in: windows, owner: pid, menuBarRows: rows)
  }

  struct WindowSnapshot: Sendable {
    let visibleIDs: Set<UInt32>
    let panelIDs: Set<UInt32>
    let normalWindowIDs: Set<UInt32>
  }

  nonisolated static func windowSnapshot(in windows: [[String: Any]]?, owner pid: Int32,
    menuBarRows: [CGRect]) -> WindowSnapshot? {
    guard let windows else { return nil }
    var visible: Set<UInt32> = []
    var panels: Set<UInt32> = []
    var normalWindows: Set<UInt32> = []
    for window in windows {
      guard let owner = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
      guard owner == pid else { continue }
      guard let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return nil }
      // Once observed, presence is independent of later window shape or level.
      visible.insert(id)
      guard let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
        let bounds = window[kCGWindowBounds as String] as? [String: Any],
        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
        isPanelWindow(frame: frame, layer: layer, menuBarRows: menuBarRows) else { continue }
      if layer == Int(CGWindowLevelForKey(.normalWindow)) {
        normalWindows.insert(id)
      } else {
        panels.insert(id)
      }
    }
    return WindowSnapshot(visibleIDs: visible, panelIDs: panels, normalWindowIDs: normalWindows)
  }

  nonisolated static func isPanelWindow(frame: CGRect, layer: Int, menuBarRows: [CGRect]) -> Bool {
    guard frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
      frame.width > 0, frame.height > 0 else { return false }
    guard layer == Int(CGWindowLevelForKey(.statusWindow)) else { return true }
    guard !menuBarRows.isEmpty else { return false }
    return !menuBarRows.contains {
      frame.minY < $0.maxY && frame.maxY > $0.minY && frame.height <= 2 * $0.height
    }
  }

  private func receive(_ menu: AXUIElement, notification: CFString) {
    guard !cancelled else { return }
    if notification as String == kAXMenuOpenedNotification {
      dismissalState.menuOpened()
      if !openMenus.contains(where: { CFEqual($0, menu) }) { openMenus.append(menu) }
    } else if notification as String == kAXMenuClosedNotification,
      let index = openMenus.firstIndex(where: { CFEqual($0, menu) }) {
      openMenus.remove(at: index)
      if openMenus.isEmpty { dismissalState.menusClosed(at: .now) }
    }
  }

  struct DismissalState {
    let windowsBefore: Set<UInt32>?
    private var observedPanels: Set<UInt32> = []
    private var observedNormalWindows: Set<UInt32> = []
    private var observedMenu = false
    private var menuIsOpen = false
    private var lastMenuClose: ContinuousClock.Instant?
    private var lastWindowClose: ContinuousClock.Instant?

    init(windowsBefore: Set<UInt32>?) { self.windowsBefore = windowsBefore }

    // A normal-level window can be a custom panel or an ordinary app window.
    // A native menu or panel supersedes that fallback for this handoff.
    var observedWindowIDs: Set<UInt32> {
      observedMenu || !observedPanels.isEmpty ? observedPanels : observedNormalWindows
    }

    var observedInterface: Bool { observedMenu || !observedWindowIDs.isEmpty }

    mutating func menuOpened() {
      observedMenu = true
      menuIsOpen = true
      lastMenuClose = nil
    }

    mutating func menusClosed(at now: ContinuousClock.Instant) {
      menuIsOpen = false
      lastMenuClose = now
    }

    mutating func dismissed(currentWindows: Set<UInt32>?, candidatePanels: Set<UInt32>? = nil,
      candidateNormalWindows: Set<UInt32> = [],
      ownerTerminated: Bool = false, at now: ContinuousClock.Instant) -> Bool {
      if ownerTerminated { return true }
      if let windowsBefore, let currentWindows {
        observedPanels.formUnion((candidatePanels ?? currentWindows).subtracting(windowsBefore))
        if !observedMenu, observedPanels.isEmpty {
          observedNormalWindows.formUnion(candidateNormalWindows.subtracting(windowsBefore))
        }
        if !observedWindowIDs.isEmpty, currentWindows.isDisjoint(with: observedWindowIDs) {
          if lastWindowClose == nil { lastWindowClose = now }
        } else { lastWindowClose = nil }
      } else { lastWindowClose = nil }
      guard observedInterface, !menuIsOpen else { return false }
      if observedMenu {
        guard let lastMenuClose, lastMenuClose.duration(to: now) >= .milliseconds(150) else { return false }
      }
      if !observedWindowIDs.isEmpty {
        guard let lastWindowClose, lastWindowClose.duration(to: now) >= .milliseconds(150) else { return false }
      }
      return true
    }
  }
}
