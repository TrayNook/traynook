import AppKit
import SwiftUI
import Carbon
import InventoryIdentityCore

@main
enum TrayNookApp {
  @MainActor static func main() {
    if CommandLine.arguments.contains("--diagnose") {
      let snapshot = AccessibilityInventoryScanner().scan()
      print("Accessibility: \(snapshot.permission.rawValue)")
      print("Inventory: \(snapshot.completeness.rawValue)")
      print("Items: \(snapshot.metrics.sourceItemCount)")
      print("Incomplete apps: \(snapshot.metrics.incompleteApplicationCount)")
      print("Scan milliseconds: \(Int(snapshot.metrics.durationMilliseconds))")
      print("Screen Recording: \(ProxyImageCapture.isAuthorized ? "granted" : "not granted")")
      if ProxyImageCapture.isAuthorized {
        let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] ?? []
        let layer = Int(CGWindowLevelForKey(.statusWindow))
        let status = windows.filter { $0.windowLayer == layer }
        var onscreen = 0, captured = 0, offscreenCaptured = 0
        for window in status {
          let isOnscreen = window.windowIsOnscreen == true
          if isOnscreen { onscreen += 1 }
          guard let id = window.windowID, let rect = window.windowBounds,
            ProxyImageCapture.capture(windowID: id, frame: ItemFrame(rect)) != nil else { continue }
          captured += 1
          if !isOnscreen { offscreenCaptured += 1 }
        }
        // Offscreen windows are expected to fail: the public API does not composite them.
        print("Status windows: \(status.count) (\(onscreen) onscreen, \(status.count - onscreen) offscreen)")
        print("Captured onscreen: \(captured - offscreenCaptured) of \(onscreen); captured offscreen: \(offscreenCaptured)")
      }
      return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    withExtendedLifetime(delegate) {}
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, NSMenuItemValidation {
  private var launcher: NSStatusItem!
  private var model: AppModel!
  private var settingsWindow: NSWindow?
  private var settingsSize: SettingsWindowSize?
  private let updates = UpdateController()
  private let popover = NSPopover()
  private var dropdownRequest = 0
  private var dropdownPreviousApplication: NSRunningApplication?
  private var dropdownEscapeMonitor: Any?
  private var dropdownEscapeSession = DropdownEscapeSession()
  private let smokeTest = CommandLine.arguments.contains("--smoke-test")
  private let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)

  func applicationDidFinishLaunching(_ notification: Notification) {
    launcher = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    launcher.behavior = []
    setUpdateReminder(false)
    launcher.button?.target = self
    launcher.button?.action = #selector(launcherClicked)
    launcher.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    let native = NativeMenuBarController(launcher: launcher)
    if smokeTest && !native.verifyDisplayChangeBehavior() {
      native.remove()
      fputs("TRAYNOOK_MODEL_SMOKE_FAILED\n", stderr)
      exit(1)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let store = LayoutStore(url: support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.mahenzon.TrayNook.dev")
      .appendingPathComponent("layout.json"))
    model = AppModel(native: native, store: smokeTest ? nil : store)
    model.closeDropdown = { [weak self] restore in self?.dismissDropdown(restoringFocus: restore) }
    model.showSettings = { [weak self] in self?.openSettings() }
    model.settingsIsKey = { [weak self] in self?.settingsWindow?.isKeyWindow == true }
    updates.onReminderChange = { [weak self] in self?.setUpdateReminder($0) }
    updates.start()
    installMainMenu()
    popover.behavior = .transient
    popover.delegate = self
    popover.animates = false
    NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(environmentChanged), name: name, object: nil)
    }
    if smokeTest {
      Task { @MainActor in
        // Opening Settings first would activate the app and mask failures
        // on the first launcher action after a background launch.
        // Cold SwiftUI layout can take longer than the focus timeout, which
        // starts only after the popover appears. Await the actual request.
        await self.handleLauncherClick()?.value
        guard self.model.dropdownShown, self.popover.isShown, !self.model.canEdit, NSApp.isActive,
          self.popover.contentViewController?.view.window?.isKeyWindow == true else {
          fputs("TRAYNOOK_PERMISSION_BLOCKED_DROPDOWN opened=\(self.model.dropdownShown) shown=\(self.popover.isShown) editable=\(self.model.canEdit) active=\(NSApp.isActive) key=\(self.popover.contentViewController?.view.window?.isKeyWindow == true)\n", stderr); exit(1)
        }
        self.popover.performClose(nil)
        self.model.selectedTab = 1
        self.openSettings()
        try? await Task.sleep(for: .seconds(1))
        guard let button = self.launcher.button, button.window != nil, let window = self.settingsWindow,
          window.isVisible, window.contentView != nil, !self.model.native.isConcealed,
          self.model.selectedTab == 0
        else { fputs("TRAYNOOK_SMOKE_FAILED\n", stderr); exit(1) }
        NSApp.deactivate()
        try? await Task.sleep(for: .milliseconds(100))
        let ownsKeyboard = await self.popover.showDropdown(content: DropdownView(model: self.model, maximumWidth: 700),
          relativeTo: button, activating: true)
        guard ownsKeyboard, self.popover.isShown,
          self.popover.contentViewController?.view.window?.isKeyWindow == true else {
          fputs("TRAYNOOK_POINTER_DROPDOWN_FOCUS_FAILED\n", stderr); exit(1)
        }
        self.popover.performClose(nil)
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
          CommandLine.arguments.indices.contains(index + 1), let view = window.contentView,
          let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
          view.cacheDisplay(in: view.bounds, to: bitmap)
          try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
        }
        print("TRAYNOOK_SMOKE_OK")
        NSApp.terminate(nil)
      }
    } else {
      DiagnosticHistory.shared.record(.lifecycle, outcome: .started, build: build)
      // Settings opens only when something needs the user: a missing
      // permission, nothing hidden yet, or a failed launch restore (AppModel).
      model.start()
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    stopDropdownEscapeMonitoring()
    model?.stop()
    if let launcher { NativeMenuBarController.removePreservingPosition(launcher) }
    DiagnosticHistory.shared.recordAppExit(build: build)
    return .terminateNow
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationDidBecomeActive(_ notification: Notification) {
    guard !smokeTest, settingsWindow?.isVisible == true, let model else { return }
    model.invalidateApplicationIcons()
    if model.selectedTab == 2 { model.refreshLoginStatus() }
  }
  func popoverDidShow(_ notification: Notification) {
    // Key events can arrive before the focus check resumes.
    startDropdownEscapeMonitoring()
  }
  func popoverDidClose(_ notification: Notification) {
    stopDropdownEscapeMonitoring()
    dropdownPreviousApplication = nil
    model.dropdownClosed()
  }
  func windowWillClose(_ notification: Notification) {
    guard (notification.object as? NSWindow) === settingsWindow else { return }
    NSApp.setActivationPolicy(.accessory)
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    modelLog.notice("settings: reopen event")
    openSettings(); return true
  }
  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { model.undoManager }

  @objc private func environmentChanged(_ notification: Notification) {
    dropdownRequest += 1
    model.environmentChanged(notification.name.rawValue)
    popover.performClose(nil)
  }

  @objc private func launcherClicked() {
    _ = handleLauncherClick()
  }

  private func handleLauncherClick() -> Task<Void, Never>? {
    dropdownRequest += 1
    let request = dropdownRequest
    guard let button = launcher.button else { return nil }
    if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
      launcher.menu = applicationMenu(forLauncher: true)
      button.performClick(nil)
      launcher.menu = nil
      return nil
    }
    if popover.isShown { dismissDropdown(restoringFocus: true); return nil }
    let keyboardEntry = Self.focusesDropdownSettings(for: NSApp.currentEvent?.type,
      voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
    let previousApplication = NSWorkspace.shared.frontmostApplication
    modelLog.notice("tray click: busy=\(self.model.busy) pending=\(self.model.native.hasPendingActivation) concealed=\(self.model.concealed)")
    return Task { @MainActor [weak self] in
      guard let self, self.dropdownRequest == request, let button = self.launcher.button else { return }
      // Activation may take several run-loop turns. An intervening switch
      // to another app supersedes the request just like another tray click.
      @MainActor func shouldPresent() -> Bool {
        guard self.dropdownRequest == request else { return false }
        guard let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return true }
        return foreground == previousApplication?.processIdentifier || foreground == getpid()
      }
      guard shouldPresent() else { return }
      self.dropdownPreviousApplication = previousApplication
      let width = min(700, (button.window?.screen?.visibleFrame.width ?? 700) - 40)
      let ownsKeyboard = await self.popover.showDropdown(content: DropdownView(model: self.model, maximumWidth: width,
        focusesSettings: keyboardEntry, onDismiss: { [weak self] in self?.dismissDropdown(restoringFocus: true) }),
        relativeTo: button, activating: true, shouldPresent: shouldPresent,
        onAbandon: { [presentation = self.model.dropdownPresentation] in
          self.model.invalidateDropdownPresentation(presentation)
        })
      guard self.dropdownRequest == request else { return }
      guard ownsKeyboard, self.popover.isShown else {
        if self.smokeTest {
          let window = self.popover.contentViewController?.view.window
          fputs("TRAYNOOK_FOCUS_FAILED current=\(shouldPresent()) shown=\(self.popover.isShown) active=\(NSApp.isActive) key=\(window?.isKeyWindow == true) canKey=\(window?.canBecomeKey == true)\n", stderr)
        }
        self.dismissDropdown(restoringFocus: shouldPresent())
        return
      }
      self.model.dropdownOpened()
    }
  }

  static func focusesDropdownSettings(for eventType: NSEvent.EventType?, voiceOver: Bool) -> Bool {
    if voiceOver { return true }
    switch eventType {
    case .leftMouseDown?, .leftMouseUp?: return false
    default: return true
    }
  }

  private func dismissDropdown(restoringFocus: Bool) {
    // performClose can synchronously clear the saved app or open another UI.
    let request = dropdownRequest
    let previous = restoringFocus && NSApp.isActive ? dropdownPreviousApplication : nil
    dropdownPreviousApplication = nil
    popover.performClose(nil)
    guard let previous, request == dropdownRequest, NSApp.isActive,
      NSWorkspace.shared.frontmostApplication == .current,
      previous != .current, !previous.isTerminated, !previous.isHidden else { return }
    if #available(macOS 14, *) {
      NSApp.yieldActivation(to: previous)
      previous.activate(from: .current, options: [])
    } else {
      previous.activate(options: [])
    }
  }

  private func startDropdownEscapeMonitoring() {
    stopDropdownEscapeMonitoring()
    dropdownEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
      let consumed = MainActor.assumeIsolated {
        guard let self else { return false }
        let ownsKeyboard = self.popover.isShown
          && self.popover.contentViewController?.view.window?.isKeyWindow == true
        switch self.dropdownEscapeSession.handle(event, ownsKeyboard: ownsKeyboard) {
        case .pass: return false
        case .consume: return true
        case .dismiss:
          self.dismissDropdown(restoringFocus: true)
          return true
        }
      }
      return consumed ? nil : event
    }
  }

  private func stopDropdownEscapeMonitoring() {
    if let dropdownEscapeMonitor { NSEvent.removeMonitor(dropdownEscapeMonitor) }
    dropdownEscapeMonitor = nil
    dropdownEscapeSession.reset()
  }

  @objc func openSettings() {
    // Capture the invoking display before closing the popover or activating the app.
    let pointer = NSEvent.mouseLocation
    let display = NSScreen.screens.first { $0.frame.contains(pointer) }
      ?? popover.contentViewController?.view.window?.screen ?? launcher.button?.window?.screen ?? NSScreen.main
    if !smokeTest { model.invalidateApplicationIcons() }
    model.selectedTab = 0
    dropdownRequest += 1
    popover.performClose(nil)
    if settingsWindow == nil {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 540),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      window.title = L("TrayNook Settings")
      let size = SettingsWindowSize(window: window)
      settingsSize = size
      window.contentViewController = NSHostingController(rootView: SettingsView(model: model, updates: updates,
        windowSize: size))
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.center()
      if !smokeTest { window.setFrameAutosaveName("TrayNookSettings") }
      settingsWindow = window
    }
    // Visible in Cmd-Tab and the Dock only while Settings is open.
    NSApp.setActivationPolicy(.regular)
    settingsWindow?.collectionBehavior.insert(.moveToActiveSpace)
    if let display { settingsSize?.prepareToShow(on: display) }
    settingsWindow?.deminiaturize(nil)
    settingsWindow?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func performVisibilityAction(_ sender: NSMenuItem) {
    if let action = sender.representedObject as? VisibilityAction { model.performVisibilityAction(action) }
  }
  @objc private func quit() { NSApp.terminate(nil) }
  @objc private func checkForUpdates() { updates.checkNow() }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    menuItem.action != #selector(checkForUpdates) || updates.canCheckForUpdates
  }

  private func setUpdateReminder(_ available: Bool) {
    let symbol = available ? "tray.and.arrow.down.fill" : "tray.full"
    launcher.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: L("TrayNook"))
    launcher.button?.image?.isTemplate = true
    launcher.button?.setAccessibilityLabel(available ? L("Open TrayNook — update available") : L("Open TrayNook"))
    launcher.button?.toolTip = available ? L("TrayNook — right-click to review the update")
      : L("TrayNook — click for dropdown, right-click for controls")
  }

  private func installMainMenu() {
    let menu = NSMenu()
    let appItem = NSMenuItem()
    appItem.submenu = applicationMenu(forLauncher: false)
    menu.addItem(appItem)
    let edit = NSMenu(title: L("Edit"))
    edit.addItem(withTitle: L("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
    let redo = edit.addItem(withTitle: L("Redo"), action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: L("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let editItem = NSMenuItem(title: L("Edit"), action: nil, keyEquivalent: "")
    editItem.submenu = edit; menu.addItem(editItem)
    NSApp.mainMenu = menu
  }

  private func applicationMenu(forLauncher: Bool) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = !forLauncher
    @discardableResult func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.target = self
      return item
    }
    add(L("Open Settings"), #selector(openSettings), key: ",")
    let title = forLauncher && updates.hasReminder ? L("Update Available…") : L("Check for Updates…")
    add(title, #selector(checkForUpdates)).isEnabled = updates.canCheckForUpdates
    if forLauncher, let action = model.visibilityAction {
      let item = add(action.title, #selector(performVisibilityAction(_:)))
      item.representedObject = action
      item.isEnabled = action != .resume || model.canApplyLayout
    }
    menu.addItem(.separator())
    add(L("Quit TrayNook"), #selector(quit), key: "q")
    return menu
  }
}

extension NSPopover {
  @MainActor static func waitForDropdownFocus(ownsKeyboard: () -> Bool, shouldPresent: () -> Bool,
    now: () -> ContinuousClock.Instant = { .now },
    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(10)) }) async -> Bool {
    let deadline = now().advanced(by: .seconds(1))
    while !Task.isCancelled && shouldPresent() {
      // Activation and the timer can be delivered on the same busy turn.
      // The deadline limits further waiting, not observing an already-key window.
      if ownsKeyboard() { return true }
      guard now() < deadline else { return false }
      do { try await pause() } catch { return false }
    }
    return false
  }

  @discardableResult
  func showDropdown<Content: View>(content: Content, relativeTo view: NSView, activating: Bool = false,
    shouldPresent: () -> Bool = { true }, onAbandon: () -> Void = {}) async -> Bool {
    guard shouldPresent(), !Task.isCancelled else { return false }
    let host = NSHostingController(rootView: content)
    contentViewController = host
    let presented = await Self.presentDropdown(shouldPresent: {
      shouldPresent() && !Task.isCancelled && contentViewController === host
    }, size: {
      // AppKit must position the final size before SwiftUI can grow it offscreen.
      contentSize = host.view.fittingSize
    }, show: {
      show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }, focus: {
      guard isShown, let window = host.view.window else { return false }
      @MainActor func current() -> Bool {
        isShown && contentViewController === host && host.view.window === window && shouldPresent()
      }
      // A background accessory app may have no window to activate until
      // show() returns. Request activation once for the visible popover.
      if activating {
        NSApp.activate(ignoringOtherApps: true)
        guard !Task.isCancelled, current() else { return false }
      }
      window.makeKey()
      guard activating else { return isShown && window.isKeyWindow }
      return await Self.waitForDropdownFocus(ownsKeyboard: {
        NSApp.isActive && window.isKeyWindow
      }, shouldPresent: current)
    })
    if !presented, contentViewController === host {
      // A host discarded before show has no popoverDidClose notification.
      // An obsolete request must also clean up its own visible popover.
      if !isShown { onAbandon() }
      else if !shouldPresent() { performClose(nil) }
    }
    return presented
  }

  // Sizing, showing and making the window key can each run delegate callbacks.
  @MainActor static func presentDropdown(shouldPresent: () -> Bool, size: () -> Void,
    show: () -> Void, focus: () async -> Bool) async -> Bool {
    guard shouldPresent() else { return false }
    size()
    guard shouldPresent() else { return false }
    show()
    guard shouldPresent(), await focus() else { return false }
    return shouldPresent()
  }
}
