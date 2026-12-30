import SwiftUI

/// The launcher and Settings must always offer the same way out of concealment.
enum VisibilityAction: Equatable {
  case stop, show, keepVisible, resume

  init?(busy: Bool, concealed: Bool, recovering: Bool, hasHiddenItems: Bool) {
    if busy { self = .stop }
    else if concealed { self = .show }
    else if recovering { self = .keepVisible }
    else if hasHiddenItems { self = .resume }
    else { return nil }
  }

  var title: String {
    switch self {
    case .stop: L("Stop and Show All")
    case .show: L("Show All Temporarily")
    case .keepVisible: L("Keep All Visible")
    case .resume: L("Resume Layout")
    }
  }
}

/// Only a verified return of this promotion can retire its interruption notice.
struct DropdownFeedback {
  private(set) var message: String?
  private var interruptedReturn: UUID?

  @MainActor mutating func record(_ error: Error, activation: AppModel.ActivationProgress?,
    pendingReturn: UUID?) {
    interruptedReturn = nil
    switch error {
    case NativeMenuActionError.inputInterrupted:
      let stage = activation?.stage
      if stage == .preparation || stage == .delivery || stage == .selectedReturn {
        interruptedReturn = pendingReturn
      }
      switch stage {
      case .previousReturn, .readiness, .preparation, .delivery:
        message = activation?.deliveryStarted == true
          ? L("Check the app before trying again.") : L("Couldn’t open the menu. Try again.")
      case .selectedReturn:
        message = L("Close the dropdown to return the icon.")
      default:
        message = L("Check the app before trying again.")
      }
    case NativeMenuActionError.inventoryUnavailable where activation?.stage == .preparation:
      message = L("Couldn’t verify this icon. Click it to try again.")
    default:
      message = error.localizedDescription
    }
  }

  mutating func restored(_ id: UUID?) {
    guard let id, id == interruptedReturn else { return }
    self = Self()
  }
}

extension AppModel {
  var visibilityAction: VisibilityAction? {
    VisibilityAction(busy: busy || observingMenu, concealed: concealed, recovering: awaitingLayoutRecovery,
      hasHiddenItems: !hiddenKeys.isEmpty)
  }

  func performVisibilityAction(_ action: VisibilityAction) {
    // A menu can stay open across an operation or a recovery. Never invert the requested action.
    if action == .resume {
      guard visibilityAction == .resume, canApplyLayout else { return }
      toggleConcealment()
    } else {
      reveal(keepingVisible: action == .stop || action == .keepVisible)
    }
  }

  func placementMismatch(_ item: SavedItem) -> Bool {
    if concealed, item.placement != .menuBar, hasVisibleMirror(item.id) { return true }
    if concealed, item.placement == .menuBar, offscreenMenuBarKeys.contains(item.id) { return true }
    guard !busy, concealed, canEdit, let live = liveItem(item.id), isManageable(live),
      let behind = observedBoundarySide(of: live) else { return false }
    return behind != (item.placement != .menuBar)
  }

  var deferredPlacementGuidance: String? {
    guard !deferredPlacements.requests.isEmpty else { return nil }
    if deferredPlacements.paused { return L("Moves paused. Your changes are saved.") }
    if !canEdit { return L("Changes saved. Checking menu-bar items…") }
    return L("Changes saved. Moves resume when input stops.")
  }

  var layoutVisibilityGuidance: String? {
    switch visibilityAction {
    case .keepVisible:
      if waitingForLauncher {
        return L("Show the menu bar or free up space. TrayNook will retry when its icon is visible.")
      }
      return L("Your layout is saved. TrayNook will retry when the menu bar is ready.")
    case .resume:
      return resumesOnOpen ? L("Items are visible. Opening the tray resumes your saved layout.")
        : L("Items stay visible until you choose Resume Layout or Apply Saved Layout.")
    default: return nil
    }
  }

  var dropdownGuidance: String? {
    if recoveryRequired { return L("Open Settings to recover your layout.") }
    if !permissionGranted { return L("Allow Accessibility in Settings to use your dropdown.") }
    if observingMenu { return L("Waiting for the app’s menu to close…") }
    if busy { return L("Updating the menu bar…") }
    if let dropdownFailure { return dropdownFailure }
    if !canApplyLayout {
      return dropdownSelections.contains(where: canActivate)
        ? L("Click an item to check it again and open its menu.") : L("Checking menu-bar items…")
    }
    if waitingForLauncher { return layoutVisibilityGuidance }
    if reapplyNotBefore != nil || deferredPlacements.isWaiting {
      return L("Close the dropdown to resume pending moves.")
    }
    if let deferredPlacementGuidance { return deferredPlacementGuidance }
    if usingProtectedTimeouts { return L("Unresponsive apps stay visible. Editing resumes when they respond.") }
    guard dropdownSelections.isEmpty else { return nil }
    if !layout.items.contains(where: { $0.placement == .dropdown }) {
      return L("Add icons to Dropdown in Layout.")
    }
    return L("No dropdown apps are available. Select “Show system and offline items” in Layout.")
  }
}

struct PreviewMove: Equatable {
  let destination: Placement
  var before: String?

  /// Vertical arrows follow list order. Horizontal arrows change the destination.
  static func step(_ direction: MoveCommandDirection, id: String, from source: Placement,
    order: [String], rightToLeft: Bool) -> Self? {
    guard let index = order.firstIndex(of: id),
      let row = Placement.allCases.firstIndex(of: source) else { return nil }
    switch direction {
    case .left, .right:
      let next = row + ((direction == .left) != rightToLeft ? -1 : 1)
      guard Placement.allCases.indices.contains(next) else { return nil }
      return Self(destination: Placement.allCases[next])
    case .up, .down:
      let earlier = direction == .up
      guard order.indices.contains(index + (earlier ? -1 : 1)) else { return nil }
      let anchor = earlier ? index - 1 : index + 2
      return Self(destination: source, before: order.indices.contains(anchor) ? order[anchor] : nil)
    @unknown default:
      return nil
    }
  }
}

/// macOS gives several independent icons the same owner name (Control Center).
/// Keep the full owner and live description in the tooltip and VoiceOver label.
enum PreviewLabel {
  static func title(for key: String, name: String) -> String {
    systemItem(for: key)?.title ?? name
  }

  static func systemItem(for key: String) -> (title: String, symbol: String)? {
    guard key.hasPrefix("com.apple.") else { return nil }
    switch key.split(whereSeparator: { $0 == "." || $0 == "#" }).last {
    case "KerberosMenuExtra": return (L("Kerberos"), "key")
    case "TextInputMenuAgent": return (L("Input Menu"), "keyboard")
    case "now-playing": return (L("Now Playing"), "play.circle")
    case "sound": return (L("Sound"), "speaker.wave.2")
    case "bluetooth": return (L("Bluetooth"), "dot.radiowaves.left.and.right")
    case "battery": return (L("Battery"), "battery.75percent")
    case "wifi": return (L("Wi-Fi"), "wifi")
    case "controlcenter": return (L("Control Center"), "switch.2")
    case "clock": return (L("Clock"), "clock")
    case "audiovideo": return (L("Audio & Video"), "video")
    case "focusmodes": return (L("Focus"), "moon")
    case "screenmirroring": return (L("Screen Mirroring"), "display")
    case "display": return (L("Display"), "display")
    default: return nil
    }
  }
}
