import AppKit
import ApplicationServices
import InventoryIdentityCore

// This standalone swiftc harness has no SwiftPM resource bundle.
extension Bundle {
  static var module: Bundle { .main }
}

private struct CheckFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

@MainActor
private final class MovementCheck: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private var fixtureItem: NSStatusItem?
  private var reorderFixtureItems: [NSStatusItem] = []
  private var hiddenSentinelViolation = false
  private let directory = URL(fileURLWithPath: CommandLine.arguments[1])
  private var eventsURL: URL { directory.appendingPathComponent("events.txt") }
  private var controlURL: URL { directory.appendingPathComponent("control.txt") }
  private var fixtureBundle: String { "io.github.mahenzon.TrayNook.NativeCheck.Fixture.\(directory.pathExtension)" }
  private var lostPlacementFocus = false
  private var accessibilityWidthPadding: CGFloat = 0

  @objc private func placementResignedActive(_ notification: Notification) {
    lostPlacementFocus = true
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if CommandLine.arguments.contains("--source") {
      createFixture()
    } else {
      Task { exit(await runCheck()) }
    }
  }

  private func createFixture() {
    let reordering = CommandLine.arguments.contains("--reorder")
    let relaunching = CommandLine.arguments.contains("--relaunch-pair")
    if !relaunching {
      fixtureItem = makeStatusItem("Fixture", title: "F", identifier: "TrayNookNativeMovementFixture",
        width: reordering ? 20 : 36, position: 2)
    }
    if reordering || relaunching {
      let creationOrder = CommandLine.arguments.contains("--reverse-creation") ? [2, 1] : [1, 2]
      for index in creationOrder {
        reorderFixtureItems.append(makeStatusItem("FixtureOrder\(index)", title: "\(index)",
          identifier: "TrayNookNativeOrderFixture\(index)", width: 20, position: 2 + index))
      }
    }
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let command = try? String(contentsOf: self.controlURL, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: self.controlURL)
        if command == "attach", let name = NSRunningApplication.current.localizedName {
          let menu = NSMenu()
          menu.delegate = self
          menu.addItem(withTitle: "Show " + name, action: #selector(self.showFixture), keyEquivalent: "").target = self
          self.fixtureItem?.menu = menu
          self.append("attached")
          return
        }
        guard command == "clip" else { return }
        let width = NSScreen.main?.auxiliaryTopRightArea?.width ?? NSScreen.main?.frame.width ?? 800
        self.fixtureItem?.isVisible = false
        UserDefaults.standard.set(width + 100, forKey: "NSStatusItem Preferred Position Fixture")
        self.fixtureItem?.autosaveName = "Fixture"
        self.fixtureItem?.isVisible = true
      }
    }
    // Clean up even if the parent check is interrupted.
    Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.terminate(nil) }
    }
  }

  private func makeStatusItem(_ name: String, title: String, identifier: String, width: CGFloat,
    position: Int) -> NSStatusItem {
    UserDefaults.standard.set(position, forKey: "NSStatusItem Preferred Position \(name)")
    let item = NSStatusBar.system.statusItem(withLength: width)
    item.autosaveName = name
    item.button?.title = title
    item.button?.setAccessibilityIdentifier(identifier)
    item.button?.target = self
    item.button?.action = #selector(clicked)
    item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    return item
  }

  @objc private func clicked() {
    let event = NSApp.currentEvent
    let freshRightClick = event?.type == .rightMouseUp
      && ProcessInfo.processInfo.systemUptime - (event?.timestamp ?? 0) < 0.2
    append(freshRightClick ? "secondary" : "primary")
    guard let button = fixtureItem?.button else { return }
    let menu = NSMenu()
    menu.delegate = self
    menu.addItem(withTitle: "TrayNook disposable fixture", action: nil, keyEquivalent: "")
    let close = Timer(timeInterval: 0.15, target: menu,
      selector: #selector(NSMenu.cancelTracking), userInfo: nil, repeats: false)
    RunLoop.main.add(close, forMode: .common)
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
  }

  @objc private func showFixture() { append("show") }

  func menuWillOpen(_ menu: NSMenu) {
    append("menu")
    if menu === fixtureItem?.menu { menu.cancelTracking() }
  }

  private func append(_ message: String) {
    let previous = (try? String(contentsOf: eventsURL, encoding: .utf8)) ?? ""
    try? (previous + message + "\n").write(to: eventsURL, atomically: true, encoding: .utf8)
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let fixtureItem { NSStatusBar.system.removeStatusItem(fixtureItem) }
    for item in reorderFixtureItems { NSStatusBar.system.removeStatusItem(item) }
    if let bundle = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: bundle) }
  }

  private func runCheck() async -> Int32 {
    guard ["io.github.mahenzon.TrayNook", "io.github.mahenzon.TrayNook.dev"].allSatisfy({
      NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
    }) else {
      print("FAILED: Quit TrayNook before running the disposable fixture check.")
      return 1
    }
    guard AXIsProcessTrusted() else {
      print("FAILED: Accessibility is denied; no input was posted.")
      return 1
    }
    if CommandLine.arguments.contains("--relaunch-pair") {
      do {
        try await checkRelaunchedPair()
        print("NATIVE_RELAUNCH_PAIR_CHECK_PASSED")
        return 0
      } catch {
        print("FAILED: \(error.localizedDescription)")
        return 1
      }
    }
    UserDefaults.standard.set(600, forKey: "NSStatusItem Preferred Position TrayNook.HiddenBoundary")
    let launcher = NSStatusBar.system.statusItem(withLength: 24)
    launcher.button?.title = "T"
    let native = NativeMenuBarController(launcher: launcher)
    let reordering = CommandLine.arguments.contains("--reorder")
    let fixture = fixtureProcess(arguments: reordering ? ["--reorder"] : [])
    defer {
      native.remove()
      NSStatusBar.system.removeStatusItem(launcher)
      if fixture.isRunning { fixture.terminate(); fixture.waitUntilExit() }
      if let bundle = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: bundle) }
      UserDefaults.standard.removePersistentDomain(forName: fixtureBundle)
    }
    do {
      var hidden: Set<String> = []
      if let index = CommandLine.arguments.firstIndex(of: "--layout") {
        guard CommandLine.arguments.indices.contains(index + 1),
          reordering || CommandLine.arguments.contains("--clipped") else {
          throw CheckFailure("Use --layout layout.json with --clipped or --reorder.")
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        guard FileManager.default.isReadableFile(atPath: url.path) else {
          throw CheckFailure("The requested --layout file is missing or unreadable.")
        }
        hidden = try LayoutStore(url: url).load().hiddenKeys
        print("Read saved hidden placements for the temporary separator.")
      }
      try "".write(to: eventsURL, atomically: true, encoding: .utf8)
      try fixture.run()
      try await Task.sleep(for: .seconds(1))
      if reordering {
        try await checkReordering(processIdentifier: fixture.processIdentifier, native: native, hidden: hidden)
        print("NATIVE_REORDER_CHECK_PASSED")
        return 0
      }
      var source = try await readFixture(processIdentifier: fixture.processIdentifier)
      guard source.observation.isOnscreen == true else {
        throw CheckFailure("The 36-point disposable fixture does not fit; no item was moved.")
      }
      try await native.prepareLayout()
      source = try await readFixture(processIdentifier: fixture.processIdentifier)
      // AppKit can extend AX hit targets by one point per side. Measure the
      // offset on an independent control before checking both fixed lengths.
      guard let button = launcher.button, button.bounds.width > 0 else {
        throw CheckFailure("The launcher is unavailable for measuring Accessibility padding.")
      }
      accessibilityWidthPadding = button.accessibilityFrame().width - button.bounds.width
      guard (0...2).contains(accessibilityWidthPadding),
        let frame = source.observation.frame, abs(frame.width - accessibilityWidthPadding - 36) < 0.01,
        source.observation.isOnscreen == true, native.isBehindBoundary(source) == false else {
        print("Fixture AX frame=\(String(describing: source.observation.frame)), padding=\(accessibilityWidthPadding)")
        throw CheckFailure("The 36-point disposable fixture is not visible beside the launcher; no item was moved.")
      }
      try checkInvisibleBoundary()
      if CommandLine.arguments.contains("--pointer-motion") {
        try await checkActivationDuringPointerMotion(source, native: native)
        print("PASS: exactly one AX primary action during continuous pointer-motion events")
      } else {
        try await checkPlacementFocus(source, native: native)
        source = try await readFixture(processIdentifier: fixture.processIdentifier)
        try await checkActivation(source, native: native, secondary: false)
        print("PASS: primary native menu and observed dismissal")
        try await checkActivation(source, native: native, secondary: true)
        print("PASS: secondary native menu and observed dismissal")
      }
      if CommandLine.arguments.contains("--clipped") {
        try "clip".write(to: controlURL, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .seconds(0.5))
        let snapshot = try await readFixtureInventory()
        let clipped = try readFixture(processIdentifier: fixture.processIdentifier, in: snapshot)
        guard native.isClipped(clipped.observation) else {
          print("Fixture visibility=\(String(describing: clipped.observation.isOnscreen)), frame=\(String(describing: clipped.observation.frame))")
          throw CheckFailure("This display did not clip the fixture; the optional AX fallback check cannot run.")
        }
        var target = clipped
        if !hidden.isEmpty {
          // A full row has no safe promotion slot until the saved section
          // is concealed. Move only the owned fixture, never a saved source.
          guard let key = clipped.identity.persistentKey else { throw CheckFailure("Missing fixture key.") }
          // Relocating the fixture can shift a visible neighbour behind the
          // compact divider. Reposition our divider, never the neighbour.
          let allowed = hidden.union([key])
          let fixed = Set(snapshot.items.compactMap(\.identity.persistentKey)).subtracting(allowed)
          try await native.prepareLayout(fixedVisible: fixed)
          let ready = try await readFixture(processIdentifier: fixture.processIdentifier)
          guard NativeMenuBarController.preservesSourceIdentity(original: clipped, current: ready),
            ready.observation.statusWindowIdentifier == clipped.observation.statusWindowIdentifier,
            native.isClipped(ready.observation) else {
            throw CheckFailure("The clipped fixture changed while positioning the divider.")
          }
          try await native.conceal(allowedKeys: allowed)
          target = try await readFixture(processIdentifier: fixture.processIdentifier)
          guard NativeMenuBarController.preservesSourceIdentity(original: clipped, current: target),
            target.observation.statusWindowIdentifier == clipped.observation.statusWindowIdentifier,
            target.observation.isOnscreen == false, native.isBehindBoundary(target) == true else {
            throw CheckFailure("The clipped fixture did not enter the hidden section.")
          }
        }
        guard let id = target.observation.statusWindowIdentifier,
          let original = WindowMetadata.read(ids: [id]).first,
          original.pid == fixture.processIdentifier, original.isVisible == target.observation.isOnscreen,
          let pointer = CGEvent(source: nil)?.location else {
          throw CheckFailure("Could not verify the clipped fixture window and idle pointer before activation.")
        }
        try await checkActivation(target, native: native, secondary: false)
        guard native.hasPendingActivation, WindowMetadata.read(ids: [id]).first?.isVisible == true else {
          throw CheckFailure("The clipped fixture did not appear in the menu bar.")
        }
        try await native.restoreActivation()
        guard !native.hasPendingActivation, native.isConcealed == !hidden.isEmpty,
          WindowMetadata.read(ids: [id]) == [original] else {
          throw CheckFailure("The clipped fixture did not return to its original slot.")
        }
        try checkPointerReturn(to: pointer)
        print("PASS: clipped fixture AXPress and native menu dismissal restored slot and pointer")
        if target.observation.isOnscreen == false {
          // A menu that starts with Show must still open on a normal click.
          try "".write(to: eventsURL, atomically: true, encoding: .utf8)
          try "attach".write(to: controlURL, atomically: true, encoding: .utf8)
          for _ in 0..<20 {
            if try String(contentsOf: eventsURL, encoding: .utf8) == "attached\n" { break }
            try await Task.sleep(for: .milliseconds(50))
          }
          guard try String(contentsOf: eventsURL, encoding: .utf8) == "attached\n"
          else { throw CheckFailure("The fixture failed to attach its menu.") }
          do { try await native.activate(target, activation: .primary) }
          catch NativeMenuActionError.responseTimedOut { /* Check the event log without replaying. */ }
          try await Task.sleep(for: .milliseconds(200))
          guard try String(contentsOf: eventsURL, encoding: .utf8) == "attached\nmenu\n",
            native.hasPendingActivation, WindowMetadata.read(ids: [id]).first?.isVisible == true
          else { throw CheckFailure("A normal click must show the icon and open its menu without choosing Show.") }
          try await native.restoreActivation()
          guard !native.hasPendingActivation, WindowMetadata.read(ids: [id]) == [original] else {
            throw CheckFailure("The attached menu fixture did not return after dismissal.")
          }
          try "attached\n".write(to: eventsURL, atomically: true, encoding: .utf8)
          try await native.activate(target, activation: .inPlace)
          try await Task.sleep(for: .milliseconds(200))
          guard try String(contentsOf: eventsURL, encoding: .utf8) == "attached\nshow\n",
            !native.hasPendingActivation, WindowMetadata.read(ids: [id]) == [original]
          else { throw CheckFailure("Expected one Show command and no offscreen menu or promotion.") }
          try checkPointerReturn(to: pointer)
          print("PASS: normal click opened the attached menu, only explicit in-place activation chose Show")
        }
      }
      print("NATIVE_MOVEMENT_CHECK_PASSED")
      return 0
    } catch {
      print("FAILED: \(error.localizedDescription)")
      return 1
    }
  }

  private func fixtureProcess(arguments: [String]) -> Process {
    let process = Process()
    process.executableURL = directory.appendingPathComponent("Fixture.app/Contents/MacOS/NativeMovementCheck")
    process.arguments = [directory.path, "--source"] + arguments
    process.standardOutput = FileHandle.nullDevice
    return process
  }

  private func checkRelaunchedPair() async throws {
    func readPair(reversed: Bool) async throws -> (creationOrder: [String], windowIDs: [UInt32], pid: Int32) {
      var arguments = ["--relaunch-pair"]
      if reversed { arguments.append("--reverse-creation") }
      let process = fixtureProcess(arguments: arguments)
      defer {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        UserDefaults.standard.removePersistentDomain(forName: fixtureBundle)
      }
      try process.run()
      for _ in 0..<5 {
        try await Task.sleep(for: .milliseconds(350))
        let snapshot = await Task.detached { AccessibilityInventoryScanner().scan() }.value
        let pair = snapshot.items.filter { $0.observation.processIdentifier == process.processIdentifier
          && $0.observation.bundleIdentifier == fixtureBundle }
        let bound = pair.compactMap { item -> (id: UInt32, key: String)? in
          guard item.observation.isOnscreen == true, let id = item.observation.statusWindowIdentifier,
            let key = item.identity.persistentKey, key.hasPrefix(fixtureBundle + "#ax:") else { return nil }
          return (id, key)
        }.sorted { $0.id < $1.id }
        if snapshot.completeness == .complete, pair.count == 2, bound.count == 2 {
          return (bound.map(\.key), bound.map(\.id), process.processIdentifier)
        }
      }
      throw CheckFailure("Two visible disposable status items with distinct AX identities are required.")
    }

    let first = try await readPair(reversed: false)
    let second = try await readPair(reversed: true)
    guard Set(first.creationOrder).count == 2, first.creationOrder == Array(second.creationOrder.reversed()),
      first.pid != second.pid, Set(first.windowIDs).isDisjoint(with: second.windowIDs) else {
      throw CheckFailure("Reversing same-app item creation did not preserve both keys across new native bindings.")
    }
    print("PASS: both owned sibling AX keys survived relaunch with reversed native window creation order")
  }

  private func checkPointerReturn(to origin: CGPoint) throws {
    guard !CGEventSource.buttonState(.combinedSessionState, button: .left) else {
      throw CheckFailure("The left mouse button is still pressed.")
    }
    guard let current = CGEvent(source: nil)?.location else { throw CheckFailure("Missing final pointer position.") }
    guard current == origin else {
      let motion = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
      throw CheckFailure("Pointer moved by (\(current.x - origin.x), \(current.y - origin.y)) points. "
        + "Last physical motion \(motion) s ago.")
    }
  }

  private func checkReordering(processIdentifier: Int32, native: NativeMenuBarController,
    hidden: Set<String>) async throws {
    func reorder(_ targets: [ClassifiedSourceItem],
      allowing moves: MenuBarMoves = .savedOrder) async throws {
      guard let origin = CGEvent(source: nil)?.location else { throw CheckFailure("Missing initial pointer position.") }
      try await native.reorderMenuBarItems(targets, allowing: moves)
      try checkPointerReturn(to: origin)
    }

    func read() async throws -> (snapshot: InventorySnapshot, fixtures: [ClassifiedSourceItem]) {
      let snapshot = try await readFixtureInventory()
      let fixtures = snapshot.items.filter { $0.observation.bundleIdentifier == fixtureBundle }
      guard snapshot.completeness == .complete, fixtures.count == 3,
        fixtures.allSatisfy({ $0.observation.processIdentifier == processIdentifier
          && $0.identity.persistentKey != nil && $0.manageability != .protected
          && $0.observation.frame?.isUsable == true }) else {
        print("Reorder scan=\(snapshot.completeness), fixtures=\(fixtures.count), "
          + "keyed=\(fixtures.compactMap(\.identity.persistentKey).count), "
          + "protected=\(fixtures.filter { $0.manageability == .protected }.count)")
        throw CheckFailure("A complete inventory with exactly three identifiable order fixtures is required.")
      }
      return (snapshot, fixtures.sorted { $0.observation.frame!.minX < $1.observation.frame!.minX })
    }

    var observed = try await read()
    guard observed.fixtures.allSatisfy({ $0.observation.isOnscreen == true }) else {
      throw CheckFailure("The disposable pair and sentinel do not fit; no item was moved.")
    }
    // Keep existing sources visible unless the supplied layout explicitly hides them.
    let visible = Set(observed.snapshot.items.compactMap(\.identity.persistentKey)).subtracting(hidden)
    try await native.prepareLayout(keepingVisible: visible)
    observed = try await read()
    guard observed.fixtures.allSatisfy({ native.isVerifiedVisible($0) }) else {
      throw CheckFailure("All three order fixtures must fit safely in the visible menu bar.")
    }
    let sentinelKey = observed.fixtures[0].identity.persistentKey!
    let pairKeys = observed.fixtures.dropFirst().compactMap(\.identity.persistentKey)

    // A retry can only drag its own source. Use the third disposable window
    // as the right-hand anchor and restore the original order before hiding.
    let original = [sentinelKey] + pairKeys
    for requested in [[pairKeys[0], sentinelKey, pairKeys[1]], original] {
      let targets = try requested.map { key in
        guard let item = observed.fixtures.first(where: { $0.identity.persistentKey == key }),
          native.isVerifiedVisible(item) else { throw CheckFailure("A retry fixture is no longer safely visible.") }
        return item
      }
      try await reorder(targets, allowing: .only([sentinelKey]))
      observed = try await read()
      guard observed.fixtures.compactMap(\.identity.persistentKey) == requested,
        !native.isConcealed, try String(contentsOf: eventsURL, encoding: .utf8).isEmpty else {
        throw CheckFailure("The single-source retry changed unrelated order or activated a fixture.")
      }
    }
    print("PASS: one disposable source moved right and back without activating any fixture")

    for concealed in [false, true] {
      if concealed {
        guard let sentinel = observed.fixtures.first(where: { $0.identity.persistentKey == sentinelKey }) else {
          throw CheckFailure("The disposable sentinel disappeared.")
        }
        try await native.move(sentinel, toHidden: true)
        try await native.conceal(allowedKeys: hidden.union([sentinelKey]))
        observed = try await read()
      }
      for requested in [Array(pairKeys.reversed()), pairKeys] {
        let byKey = Dictionary(uniqueKeysWithValues: observed.fixtures.map { ($0.identity.persistentKey!, $0) })
        let pair = try requested.map { key in
          guard let item = byKey[key] else { throw CheckFailure("A disposable order source disappeared.") }
          return item
        }
        guard pair.allSatisfy({ native.isVerifiedVisible($0) }) else {
          throw CheckFailure("The disposable order pair is not safely visible.")
        }
        var monitor: Timer?
        var originalSentinel: WindowMetadata?
        hiddenSentinelViolation = false
        if concealed {
          guard let sentinel = byKey[sentinelKey],
            sentinel.observation.isOnscreen == false, native.isBehindBoundary(sentinel) == true,
            let id = sentinel.observation.statusWindowIdentifier,
            let hidden = WindowMetadata.read(ids: [id]).first, hidden.pid == processIdentifier, !hidden.isVisible,
            let moving = pair.first, let slot = native.statusWindowGeometry(for: moving.observation)?.frame else {
            throw CheckFailure("The sentinel is not verifiably hidden before reordering.")
          }
          originalSentinel = hidden
          // WindowServer closes the dragged item's gap during the drag. The
          // whole hidden row can shift one slot, then must settle exactly back.
          let witness = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
              guard let self else { return }
              guard native.isConcealed, let sample = WindowMetadata.read(ids: [id]).first,
                sample.pid == hidden.pid, !sample.isVisible, sample.frame.size == hidden.frame.size,
                sample.frame.minY == hidden.frame.minY,
                abs(sample.frame.minX - hidden.frame.minX) <= slot.width else {
                self.hiddenSentinelViolation = true
                return
              }
            }
          }
          monitor = witness
          RunLoop.main.add(witness, forMode: .common)
        }
        defer { monitor?.invalidate() }
        if concealed && requested != pairKeys {
          try await checkCancelledReorder(pair, native: native)
          observed = try await read()
          let unchanged = observed.fixtures.compactMap(\.identity.persistentKey).filter { pairKeys.contains($0) }
          guard unchanged == pairKeys, native.isConcealed, !hiddenSentinelViolation,
            let originalSentinel, WindowMetadata.read(ids: [originalSentinel.id]) == [originalSentinel] else {
            throw CheckFailure("Cancelling reorder during validation changed order or revealed the sentinel.")
          }
          print("PASS: in-flight concealed reorder cancellation preserved the pair and sentinel")
        }
        try await reorder(pair)
        monitor?.invalidate()
        observed = try await read()
        let actual = observed.fixtures.compactMap(\.identity.persistentKey).filter { pairKeys.contains($0) }
        guard actual == requested, native.isConcealed == concealed, !hiddenSentinelViolation,
          try String(contentsOf: eventsURL, encoding: .utf8).isEmpty else {
          throw CheckFailure("Native order, concealment, or no-activation verification failed.")
        }
        if concealed {
          guard let originalSentinel, WindowMetadata.read(ids: [originalSentinel.id]) == [originalSentinel],
            let sentinel = observed.fixtures.first(where: { $0.identity.persistentKey == sentinelKey }),
            sentinel.observation.statusWindowIdentifier == originalSentinel.id,
            sentinel.observation.isOnscreen == false, native.isBehindBoundary(sentinel) == true else {
            throw CheckFailure("Reordering revealed the disposable sentinel.")
          }
        }
        print("PASS: fixture order reversed/restored while \(concealed ? "concealed (sentinel stays hidden)" : "revealed"), no activation")
      }
    }
  }

  private func checkCancelledReorder(_ pair: [ClassifiedSourceItem], native: NativeMenuBarController) async throws {
    let task = Task { try await native.reorderMenuBarItems(pair) }
    defer { task.cancel() }
    // The controller becomes busy before its first asynchronous inventory read.
    // Cancel during that validation, before any physical move is allowed.
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
    while !native.isBusy && ContinuousClock.now < deadline { await Task.yield() }
    guard native.isBusy else { throw CheckFailure("Reorder did not enter cancellable validation.") }
    task.cancel()
    do {
      try await task.value
      throw CheckFailure("Reorder completed despite cancellation during validation.")
    } catch is CancellationError {
      guard !native.isBusy, !CGEventSource.buttonState(.combinedSessionState, button: .left) else {
        throw CheckFailure("Cancelling reorder left input held or the controller busy.")
      }
    }
  }

  private func checkPlacementFocus(_ source: ClassifiedSourceItem,
    native: NativeMenuBarController) async throws {
    let settings = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 240),
      styleMask: [.titled], backing: .buffered, defer: false)
    settings.title = "TrayNook placement focus check"
    settings.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    defer { settings.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(300))
    guard NSApp.isActive, NSApp.keyWindow === settings else {
      throw CheckFailure("The check could not activate its Settings window.")
    }
    lostPlacementFocus = false
    NotificationCenter.default.addObserver(self, selector: #selector(placementResignedActive(_:)),
      name: NSApplication.didResignActiveNotification, object: NSApp)
    defer { NotificationCenter.default.removeObserver(self,
      name: NSApplication.didResignActiveNotification, object: NSApp) }
    var current = try await readFixture(processIdentifier: source.observation.processIdentifier)
    for cycle in 1...3 {
      for hidden in [true, false] {
        try checkInvisibleBoundary()
        if cycle == 1 && hidden {
          try await checkCoveredPlacement(current, native: native, settings: settings)
        } else {
          try await native.move(current, toHidden: hidden)
        }
        current = try await readFixture(processIdentifier: source.observation.processIdentifier)
        guard native.isBehindBoundary(current) == hidden else {
          throw CheckFailure("Fresh inventory did not confirm the fixture's requested boundary side.")
        }
        guard !lostPlacementFocus, NSApp.isActive, NSApp.keyWindow === settings else {
          throw CheckFailure("Changing placement deactivated Settings or changed its key window.")
        }
        guard try String(contentsOf: eventsURL, encoding: .utf8).isEmpty else {
          throw CheckFailure("Changing placement activated the disposable fixture or opened its menu.")
        }
        print("PASS: cycle \(cycle), fixture \(hidden ? "behind the two-point boundary" : "in the visible section"), no activation, Settings stays active")
      }
    }
  }

  private func checkCoveredPlacement(_ source: ClassifiedSourceItem,
    native: NativeMenuBarController, settings: NSWindow) async throws {
    guard let frame = source.observation.frame, frame.isUsable else {
      throw CheckFailure("The covered-placement fixture has no usable frame.")
    }
    let center = CGPoint(x: frame.midX, y: frame.midY)
    let screens = NSScreen.screens.compactMap { screen -> (NSScreen, CGRect)? in
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
        return nil
      }
      let bounds = CGDisplayBounds(number.uint32Value)
      return bounds.contains(center) ? (screen, bounds) : nil
    }
    guard screens.count == 1, let (screen, display) = screens.first else {
      throw CheckFailure("The fixture's display cannot be identified uniquely for the overlay.")
    }
    let cocoaFrame = CGRect(x: screen.frame.minX + frame.minX - display.minX,
      y: screen.frame.maxY - (frame.maxY - display.minY), width: frame.width, height: frame.height)
    let label = "TrayNook covered-placement overlay"
    let overlay = NSPanel(contentRect: cocoaFrame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    overlay.isReleasedWhenClosed = false
    overlay.title = label
    overlay.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    overlay.hidesOnDeactivate = false
    overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    overlay.hasShadow = false
    let view = NSView(frame: CGRect(origin: .zero, size: cocoaFrame.size))
    view.setAccessibilityElement(true)
    view.setAccessibilityRole(.group)
    view.setAccessibilityLabel(label)
    overlay.contentView = view
    overlay.orderFrontRegardless()
    defer { overlay.close() }
    try await Task.sleep(for: .milliseconds(200))

    let covered = try await readFixture(processIdentifier: source.observation.processIdentifier)
    guard covered.observation.isOnscreen == true, covered.observation.frame == frame,
      NativeMenuBarController.preservesSourceIdentity(original: source, current: covered),
      NSApp.keyWindow === settings, !overlay.isKeyWindow else {
      throw CheckFailure("The overlay changed fixture identity, visibility, position, or Settings focus.")
    }
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.2)
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(center.x), Float(center.y), &element) == .success,
      let element else {
      throw CheckFailure("The covered fixture's pointer hit target is unavailable.")
    }
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success,
      pid == ProcessInfo.processInfo.processIdentifier else {
      throw CheckFailure("The harness overlay did not cover the fixture's pointer hit target.")
    }
    let description = try attribute(element, kAXDescriptionAttribute as CFString) as? String
    let title = try attribute(element, kAXTitleAttribute as CFString) as? String
    var windowTitle: String?
    if let window = try attribute(element, kAXWindowAttribute as CFString),
      CFGetTypeID(window) == AXUIElementGetTypeID() {
      windowTitle = try attribute(unsafeDowncast(window, to: AXUIElement.self),
        kAXTitleAttribute as CFString) as? String
    }
    guard [description, title, windowTitle].contains(label) else {
      throw CheckFailure("Pointer hit-testing did not identify the exact harness overlay.")
    }
    try await native.move(covered, toHidden: true)
    guard NSApp.keyWindow === settings, !overlay.isKeyWindow else {
      throw CheckFailure("Covered placement activated the overlay or changed Settings focus.")
    }
    print("PASS: window-addressed hidden placement bypasses the verified nonactivating overlay")
  }

  private func checkInvisibleBoundary() throws {
    let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
    guard let extras = try attribute(application, "AXExtrasMenuBar" as CFString),
      CFGetTypeID(extras) == AXUIElementGetTypeID(),
      let children = try attribute(unsafeDowncast(extras, to: AXUIElement.self),
        kAXChildrenAttribute as CFString) as? [AXUIElement] else {
      throw CheckFailure("The harness's own menu-bar controls are unavailable.")
    }
    let matches = try children.filter {
      try attribute($0, kAXDescriptionAttribute as CFString) as? String == "TrayNook hidden section separator"
    }
    guard matches.count == 1, let boundary = matches.first,
      let sizeValue = try attribute(boundary, kAXSizeAttribute as CFString),
      CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
      throw CheckFailure("The harness's exact hidden boundary cannot be measured.")
    }
    let value = unsafeDowncast(sizeValue, to: AXValue.self)
    var size = CGSize.zero
    let title = try attribute(boundary, kAXTitleAttribute as CFString)
    guard AXValueGetType(value) == .cgSize, AXValueGetValue(value, .cgSize, &size),
      abs(size.width - accessibilityWidthPadding - 2) < 0.01, title == nil || title as? String == "" else {
      throw CheckFailure("Placement regression requires an invisible two-point boundary, measured \(size).")
    }
  }

  private func attribute(_ element: AXUIElement, _ name: CFString) throws -> CFTypeRef? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name, &value)
    guard result == .success || result == .attributeUnsupported || result == .noValue else {
      throw CheckFailure("The harness's own Accessibility attributes could not be read.")
    }
    return value
  }

  private func readFixture(processIdentifier: Int32) async throws -> ClassifiedSourceItem {
    let snapshot = try await readFixtureInventory()
    return try readFixture(processIdentifier: processIdentifier, in: snapshot)
  }

  private func readFixture(processIdentifier: Int32, in snapshot: InventorySnapshot) throws -> ClassifiedSourceItem {
    let matches = snapshot.items.filter { $0.observation.bundleIdentifier == fixtureBundle }
    guard snapshot.completeness == .complete, matches.count == 1,
      let source = matches.first, source.observation.processIdentifier == processIdentifier else {
      print("Movement scan=\(snapshot.completeness), fixtures=\(matches.count), "
        + "failures=\(snapshot.metrics.firstFailures.map(\.operation))")
      throw CheckFailure("A complete inventory with our exact fixture process is unavailable.")
    }
    return source
  }

  private func checkActivation(_ source: ClassifiedSourceItem,
    native: NativeMenuBarController, secondary: Bool) async throws {
    try "".write(to: eventsURL, atomically: true, encoding: .utf8)
    let observer = await NativeMenuInteraction(processIdentifier: source.observation.processIdentifier)
    defer { observer?.cancel() }
    do { try await native.activate(source, activation: secondary ? .secondaryMouse : .primary) }
    catch NativeMenuActionError.responseTimedOut {
      // AX menus can hold the synchronous response until dismissal. Observe
      // delivery and closure without issuing the action a second time.
    }
    guard await observer?.waitForDismissal() == true else {
      throw CheckFailure("The fixture's native menu dismissal was not observed.")
    }
    let events = try String(contentsOf: eventsURL, encoding: .utf8)
    let lines = events.split(separator: "\n")
    guard lines.filter({ $0 == (secondary ? "secondary" : "primary") }).count == 1,
      lines.filter({ $0 == (secondary ? "primary" : "secondary") }).isEmpty,
      lines.filter({ $0 == "menu" }).count == 1 else {
      throw CheckFailure("The fixture did not receive the expected native action.")
    }
  }

  /// Keep the recent HID movement signal active without displacing the pointer
  /// or clicking any application. The old physical-click path waits for this
  /// signal to stop; an explicitly advertised AXPress must not need that wait.
  private func checkActivationDuringPointerMotion(_ source: ClassifiedSourceItem,
    native: NativeMenuBarController) async throws {
    guard source.observation.actions.contains(kAXPressAction as String) else {
      throw CheckFailure("The fixture does not advertise AXPress.")
    }
    let timer = Timer(timeInterval: 0.04, repeats: true) { _ in
      guard let point = CGEvent(source: nil)?.location,
        let eventSource = CGEventSource(stateID: .privateState),
        let event = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved,
          mouseCursorPosition: point, mouseButton: .left) else { return }
      event.flags = []
      event.post(tap: .cghidEventTap)
    }
    RunLoop.main.add(timer, forMode: .common)
    defer { timer.invalidate() }
    try await Task.sleep(for: .seconds(0.12))
    guard CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved) < 0.2 else {
      throw CheckFailure("The test could not establish the recent physical-motion signal.")
    }
    print("CHECK: recent HID pointer-motion signal is active; invoking the fixture once")
    try await checkActivation(source, native: native, secondary: false)
  }
}

@main
enum NativeMovementCheck {
  @MainActor static func main() {
    guard CommandLine.arguments.count > 1 else { exit(2) }
    let app = NSApplication.shared
    let delegate = MovementCheck()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    app.run()
    withExtendedLifetime(delegate) {}
  }
}
