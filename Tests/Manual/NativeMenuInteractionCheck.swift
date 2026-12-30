import AppKit
import ApplicationServices

/// A cross-process menu check. It opens only its own disposable
/// window and menu, generates no pointer input, and creates no status items.
@MainActor final class MenuCheckDelegate: NSObject, NSApplicationDelegate {
  let signal: URL
  private var sourceWindow: NSWindow?
  var succeeded = false
  var isSource: Bool { CommandLine.arguments.contains("--source") }

  init(signal: URL) { self.signal = signal }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if isSource {
      let window = NSWindow(contentRect: NSRect(x: 260, y: 240, width: 360, height: 180),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.title = "TrayNook existing-window fixture"
      window.isReleasedWhenClosed = false
      window.makeKeyAndOrderFront(nil)
      sourceWindow = window
      try? String(window.windowNumber).write(to: signal.appendingPathExtension("window"),
        atomically: true, encoding: .utf8)
      try? Data().write(to: signal.appendingPathExtension("ready"))
      Timer.scheduledTimer(timeInterval: 0.05, target: self,
        selector: #selector(openMenu(_:)), userInfo: nil, repeats: true)
      Timer.scheduledTimer(timeInterval: 15, target: NSApp!,
        selector: #selector(NSApplication.terminate(_:)), userInfo: nil, repeats: false)
    } else {
      Task { await check() }
    }
  }

  @objc private func openMenu(_ timer: Timer) {
    let held = FileManager.default.fileExists(atPath: signal.appendingPathExtension("hold").path)
    if held {
      timer.invalidate()
    } else {
      guard FileManager.default.fileExists(atPath: signal.path) else { return }
      try? FileManager.default.removeItem(at: signal)
    }
    let menu = NSMenu()
    menu.addItem(withTitle: "TrayNook disposable menu check", action: nil, keyEquivalent: "")
    let close = Timer(timeInterval: held ? 2.5 : 0.25, target: menu,
      selector: #selector(NSMenu.cancelTracking), userInfo: nil, repeats: false)
    RunLoop.main.add(close, forMode: .common)
    menu.popUp(positioning: nil, at: NSPoint(x: 100, y: 100), in: nil)
    try? Data().write(to: signal.appendingPathExtension(held ? "returned" : "closed"))
  }

  private func check() async {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = [signal.path, "--source"]
    defer {
      if child.isRunning { child.terminate(); child.waitUntilExit() }
      exit(succeeded ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    do {
      let useNotifications = !CommandLine.arguments.contains("--windows-only")
      guard !useNotifications || AXIsProcessTrusted() else {
        print("FAILED: Allow Accessibility for the terminal running this check.")
        return
      }
      try child.run()
      for _ in 0..<60 {
        if FileManager.default.fileExists(atPath: signal.appendingPathExtension("ready").path) { break }
        try await Task.sleep(for: .milliseconds(50))
      }
      guard let windowID = UInt32(try String(contentsOf: signal.appendingPathExtension("window"), encoding: .utf8)) else {
        print("FAILED: The ordinary window did not report an identifier."); return
      }
      // The source writes its marker after ordering the window, before WindowServer necessarily lists it.
      let visibilityDeadline = ContinuousClock.now.advanced(by: .seconds(2))
      while !ordinaryWindowIsVisible(windowID, owner: child.processIdentifier) {
        guard child.isRunning, ContinuousClock.now < visibilityDeadline else {
          print("FAILED: Preexisting ordinary window was not visible."); return
        }
        try await Task.sleep(for: .milliseconds(50))
      }
      func observe() async throws -> NativeMenuInteraction {
        guard let interaction = await NativeMenuInteraction(processIdentifier: child.processIdentifier,
          observeMenuNotifications: useNotifications),
          interaction.observingMenuNotifications == useNotifications else {
          throw NSError(domain: "TrayNook.MenuCheck", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Unexpected menu notification registration state."
          ])
        }
        return interaction
      }
      let interaction = try await observe()
      defer { interaction.cancel() }
      try Data().write(to: signal)
      guard await interaction.waitForDismissal(),
        FileManager.default.fileExists(atPath: signal.appendingPathExtension("closed").path),
        ordinaryWindowIsVisible(windowID, owner: child.processIdentifier) else {
        print("FAILED: Menu dismissal was not observed while the existing ordinary window stayed visible."); return
      }
      print("PASS: Menu dismissal was observed while the existing ordinary window stayed visible.")
      let owner = child.processIdentifier
      guard await !NativeMenuInteraction.allowsAutomaticReturn(of: owner, foreground: owner),
        !NativeMenuInteraction.allowsReturnPress(of: owner, foreground: owner),
        await NativeMenuInteraction.allowsAutomaticReturn(of: owner, foreground: getpid()) else {
        print("FAILED: A dismissed menu must leave its foreground editor alone."); return
      }
      print("PASS: With the existing window in front, both automatic return checks defer the drag.")

      let held = try await observe()
      defer { held.cancel() }
      try Data().write(to: signal.appendingPathExtension("hold"))
      let start = ContinuousClock.now
      let returned = signal.appendingPathExtension("returned")
      guard await !held.waitForDismissal(retainingObservationOnTimeout: true),
        held.observedInterface, start.duration(to: .now) >= .milliseconds(1500),
        !FileManager.default.fileExists(atPath: returned.path) else {
        print("FAILED: A held menu did not survive the foreground timeout."); return
      }
      while await !held.dismissalObserved() {
        guard start.duration(to: .now) < .seconds(5) else {
          print("FAILED: No dismissal after observation transfer."); return
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard FileManager.default.fileExists(atPath: returned.path),
        ordinaryWindowIsVisible(windowID, owner: child.processIdentifier) else {
        print("FAILED: The held menu was returned before dismissal or its owner exited."); return
      }
      print("PASS: A held menu survived the foreground timeout and returned after dismissal.")

      let noOpen = try await observe()
      defer { noOpen.cancel() }
      let started = ContinuousClock.now
      let unexpectedClose = await noOpen.waitForDismissal()
      let elapsed = started.duration(to: .now)
      guard !unexpectedClose, elapsed >= .seconds(1.5), elapsed < .seconds(3) else {
        print("FAILED: No-open fallback."); return
      }
      print("PASS: No menu returns false after about 1.5 seconds.")

      let cancellation = try await observe()
      defer { cancellation.cancel() }
      let waiting = Task { await cancellation.waitForDismissal() }
      try await Task.sleep(for: .milliseconds(100))
      waiting.cancel()
      guard await !waiting.value else { print("FAILED: Cancellation."); return }
      print("PASS: Cancellation returns false and removes observation.")
      succeeded = true
    } catch { print("FAILED: \(error.localizedDescription)") }
  }

  private func ordinaryWindowIsVisible(_ id: UInt32, owner: Int32) -> Bool {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains { window in
      (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id
        && (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner
        && (window[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.normalWindow))
    }
  }
}

@main enum NativeMenuInteractionCheck {
  @MainActor static func main() {
    guard CommandLine.arguments.count >= 2 else { exit(EXIT_FAILURE) }
    let app = NSApplication.shared
    let delegate = MenuCheckDelegate(signal: URL(fileURLWithPath: CommandLine.arguments[1]))
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    app.run()
    exit(delegate.succeeded ? EXIT_SUCCESS : EXIT_FAILURE)
  }
}
