import AppKit
import Testing

@testable import TrayNook

/// AppKit updates these preferences even when a test uses a memory-only layout.
@MainActor
struct StatusBarFixture {
  let launcher: NSStatusItem
  let native: NativeMenuBarController
  private let preferences: [(String, Any?)]

  static func requireAppClosed() throws {
    for id in ["io.github.mahenzon.TrayNook", "io.github.mahenzon.TrayNook.dev"] {
      try #require(Bundle.main.bundleIdentifier != id)
      try #require(NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty,
        "Quit TrayNook before creating isolated test controls.")
    }
  }

  init(length: CGFloat = 0, metadataReader: WindowMetadataReader = WindowMetadataReader(),
    configure: (NSStatusItem) -> Void = { _ in }) {
    NSApplication.shared.setActivationPolicy(.accessory)
    preferences = ["TrayNookLauncher", "TrayNook.HiddenBoundary"].flatMap { name in
      ["Preferred Position", "Visible", "VisibleCC"].map { attribute in
        let key = "NSStatusItem \(attribute) \(name)"
        return (key, UserDefaults.standard.object(forKey: key))
      }
    }
    launcher = NSStatusBar.system.statusItem(withLength: length)
    if length == 0 { launcher.isVisible = false }
    configure(launcher)
    native = NativeMenuBarController(launcher: launcher, metadataReader: metadataReader)
  }

  func close(stopping model: AppModel? = nil) {
    if let model { model.stop() } else { native.remove() }
    NativeMenuBarController.removePreservingPosition(launcher)
    let defaults = UserDefaults.standard
    for (key, value) in preferences { defaults.set(value, forKey: key) }
    defaults.synchronize()
  }
}
