import Combine
import Foundation
import Sparkle

@MainActor
final class UpdateController: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
  @Published private var controller: SPUStandardUpdaterController?
  private var observation: AnyCancellable?
  private var updater: SPUUpdater? { controller?.updater }

  var isAvailable: Bool { controller != nil }
  var canCheckForUpdates: Bool { updater?.canCheckForUpdates == true }
  var allowsAutomaticUpdates: Bool { updater?.allowsAutomaticUpdates == true }
  var checkAutomatically: Bool {
    get { updater?.automaticallyChecksForUpdates == true }
    set { updater?.automaticallyChecksForUpdates = newValue }
  }
  var automaticallyInstall: Bool {
    get { updater?.automaticallyDownloadsUpdates == true }
    set { updater?.automaticallyDownloadsUpdates = newValue }
  }

  func start() {
    guard controller == nil, Self.isSupported(info: Bundle.main.infoDictionary, arguments: CommandLine.arguments) else { return }
    Self.migratePreferences(.standard)
    let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    self.controller = controller
    let updater = controller.updater
    _ = updater.clearFeedURLFromUserDefaults()
    // Sparkle owns these preferences. Its standard update dialog can change them too.
    observation = Publishers.Merge4(
      updater.publisher(for: \.automaticallyChecksForUpdates),
      updater.publisher(for: \.automaticallyDownloadsUpdates),
      updater.publisher(for: \.allowsAutomaticUpdates),
      updater.publisher(for: \.canCheckForUpdates)
    ).sink { [weak self] _ in self?.objectWillChange.send() }
    controller.startUpdater()
  }

  func checkNow() {
    guard canCheckForUpdates else { return }
    controller?.checkForUpdates(nil)
  }

  static func isSupported(info: [String: Any]?, arguments: [String]) -> Bool {
    guard info?["CFBundleIdentifier"] as? String == "io.github.mahenzon.TrayNook",
      !arguments.contains("--smoke-test"), !arguments.contains("--diagnose"),
      let key = info?["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32,
      info?["SUFeedURL"] as? String == "https://github.com/TrayNook/traynook/releases/latest/download/appcast.xml"
    else { return false }
    return true
  }

  static func migratePreferences(_ defaults: UserDefaults) {
    let checks = defaults.object(forKey: "updates.checkAutomatically") as? Bool
    guard checks != nil || defaults.object(forKey: "updates.automaticallyDownload") != nil else { return }
    if let checks { defaults.set(checks, forKey: "SUEnableAutomaticChecks") }
    // Consent to download a ZIP did not authorize installation on quit.
    defaults.set(false, forKey: "SUAutomaticallyUpdate")
    defaults.removeObject(forKey: "updates.checkAutomatically")
    defaults.removeObject(forKey: "updates.automaticallyDownload")
  }

  // Sparkle compares build numbers. A backfilled stable release can have a higher
  // workflow run number than a prerelease of a later marketing version.
  func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
    guard let current = updater.hostBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    else { return SUAppcastItem.empty() }
    let eligible = appcast.items.filter {
      Self.isAllowed(version: $0.displayVersionString, archive: $0.fileURL, currentVersion: current)
    }
    // Leave selection to Sparkle unless we have to exclude a different release.
    if eligible.count == appcast.items.count { return nil }
    return eligible.max { $0.versionString.compare($1.versionString, options: .numeric) == .orderedAscending }
      ?? SUAppcastItem.empty()
  }

  static func isAllowed(version: String, archive: URL?, currentVersion: String) -> Bool {
    version.wholeMatch(of: /(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)/) != nil
      && version.compare(currentVersion, options: .numeric) != .orderedAscending
      && archive?.absoluteString == "https://github.com/TrayNook/traynook/releases/download/v\(version)/TrayNook-\(version).zip"
  }

  // Scheduled alerts can appear behind other apps when TrayNook is outside the Dock.
  var supportsGentleScheduledUpdateReminders: Bool { true }
  var onReminderChange: ((Bool) -> Void)?
  private(set) var hasReminder = false {
    didSet { if hasReminder != oldValue { onReminderChange?(hasReminder) } }
  }

  func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
    state: SPUUserUpdateState) {
    hasReminder = !state.userInitiated
  }

  func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
    hasReminder = false
  }

  func standardUserDriverWillFinishUpdateSession() {
    hasReminder = false
  }
}
