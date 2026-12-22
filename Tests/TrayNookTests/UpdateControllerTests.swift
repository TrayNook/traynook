import Foundation
import Sparkle
import Testing

@testable import TrayNook

@Suite("Standard Sparkle updates")
@MainActor
struct UpdateControllerTests {
  private func releaseInfo() throws -> [String: Any] {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: source.appendingPathComponent("Support/Info.plist"))
    return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
  }

  @Test("The shipped settings enable daily, signed automatic updates without profiling or local HTTP")
  func releaseConfiguration() throws {
    let info = try releaseInfo()
    #expect(info["SUEnableAutomaticChecks"] as? Bool == true)
    #expect(info["SUScheduledCheckInterval"] as? Int == 86_400)
    #expect(info["SUAutomaticallyUpdate"] as? Bool == true)
    #expect(info["SUAllowsAutomaticUpdates"] == nil)
    #expect(info["SURequireSignedFeed"] as? Bool == true)
    #expect(info["SUSignedFeedFailureExpirationInterval"] as? Int == 0)
    #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    #expect(info["SUEnableSystemProfiling"] as? Bool == false)
    #expect(info["NSAppTransportSecurity"] == nil)
  }

  // First-time AppKit initialization can block the main actor during pointer timeout tests.
  @Test("Sparkle reads the packaged preferences before any network session starts",
    .enabled(if: ProcessInfo.processInfo.environment["TRAYNOOK_APPKIT_TESTS"] == "1"))
  func sparkleSettings() throws {
    let identifier = "org.example.TrayNookTests.\(UUID())"
    let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(identifier).app")
    let contents = app.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    defer {
      UserDefaults.standard.removePersistentDomain(forName: identifier)
      try? FileManager.default.removeItem(at: app)
    }
    var info = try releaseInfo()
    info["CFBundleIdentifier"] = identifier
    info["SUPublicEDKey"] = Data(repeating: 1, count: 32).base64EncodedString()
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: contents.appendingPathComponent("Info.plist"))
    let bundle = try #require(Bundle(url: app))
    let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
    let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: nil)
    #expect(updater.feedURL?.absoluteString == info["SUFeedURL"] as? String)
    #expect(updater.automaticallyChecksForUpdates)
    #expect(updater.automaticallyDownloadsUpdates)
    #expect(updater.allowsAutomaticUpdates)
    #expect(!updater.sendsSystemProfile)
    #expect(updater.updateCheckInterval == 86_400)
    updater.automaticallyDownloadsUpdates = false
    #expect(!updater.automaticallyDownloadsUpdates)
    #expect(updater.automaticallyChecksForUpdates)
    updater.automaticallyChecksForUpdates = false
    #expect(!updater.allowsAutomaticUpdates)
    #expect(!updater.sessionInProgress)
  }

  @Test("Only normal production launches with our feed and a packaged update key can start Sparkle")
  func launchPolicy() throws {
    var info = try releaseInfo()
    #expect(!UpdateController.isSupported(info: info, arguments: []))
    for key in ["invalid", Data(repeating: 1, count: 31).base64EncodedString()] {
      info["SUPublicEDKey"] = key
      #expect(!UpdateController.isSupported(info: info, arguments: []))
    }
    info["SUPublicEDKey"] = Data(repeating: 1, count: 32).base64EncodedString()
    #expect(UpdateController.isSupported(info: info, arguments: []))
    for argument in ["--smoke-test", "--diagnose"] {
      #expect(!UpdateController.isSupported(info: info, arguments: ["TrayNook", argument]))
    }
    var dev = info
    dev["CFBundleIdentifier"] = "io.github.mahenzon.TrayNook.dev"
    #expect(!UpdateController.isSupported(info: dev, arguments: []))
    info["SUFeedURL"] = "https://example.org/appcast.xml"
    #expect(!UpdateController.isSupported(info: info, arguments: []))
  }

  @Test("The test host cannot start a real update session")
  func disabledController() {
    let updates = UpdateController()
    updates.start()
    updates.checkNow()
    #expect(!updates.isAvailable)
    #expect(!updates.canCheckForUpdates)
    #expect(!updates.allowsAutomaticUpdates)
  }

  @Test("Fresh installs use the bundle defaults and existing Sparkle preferences persist")
  func nativePreferences() throws {
    let name = "TrayNookTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    UpdateController.migratePreferences(defaults)
    #expect(defaults.object(forKey: "SUEnableAutomaticChecks") == nil)
    #expect(defaults.object(forKey: "SUAutomaticallyUpdate") == nil)
    defaults.set(false, forKey: "SUEnableAutomaticChecks")
    defaults.set(false, forKey: "SUAutomaticallyUpdate")
    UpdateController.migratePreferences(defaults)
    #expect(!defaults.bool(forKey: "SUEnableAutomaticChecks"))
    #expect(!defaults.bool(forKey: "SUAutomaticallyUpdate"))
  }

  @Test("Preserve the old check preference once and never turn download consent into automatic installation",
    arguments: [false, true])
  func legacyPreferences(checks: Bool) throws {
    let name = "TrayNookTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(checks, forKey: "updates.checkAutomatically")
    defaults.set(true, forKey: "updates.automaticallyDownload")
    UpdateController.migratePreferences(defaults)
    #expect(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == checks)
    #expect(defaults.object(forKey: "SUAutomaticallyUpdate") as? Bool == false)
    defaults.set(true, forKey: "SUAutomaticallyUpdate")
    defaults.set(!checks, forKey: "SUEnableAutomaticChecks")
    UpdateController.migratePreferences(defaults)
    #expect(defaults.bool(forKey: "SUAutomaticallyUpdate"))
    #expect(defaults.bool(forKey: "SUEnableAutomaticChecks") == !checks)
  }

  @Test("Sparkle handles numeric builds, but a later workflow must never downgrade the displayed version")
  func stableReleasePolicy() throws {
    let controller = UpdateController()
    #expect(controller.responds(to: #selector(SPUUpdaterDelegate.bestValidUpdate(in:for:))))
    let url = "https://github.com/TrayNook/traynook/releases/download/v1.10.0/TrayNook-1.10.0.zip"
    let archive = try #require(URL(string: url))
    #expect(UpdateController.isAllowed(version: "1.10.0", archive: archive, currentVersion: "1.9.9"))
    #expect(UpdateController.isAllowed(version: "1.10.0", archive: archive, currentVersion: "1.10.0"))
    #expect(!UpdateController.isAllowed(version: "1.10.0", archive: archive, currentVersion: "2.0.0"))
    for address in [url + "?other", url.replacingOccurrences(of: "github.com", with: "example.com"),
      url.replacingOccurrences(of: "https:", with: "http:"), url.replacingOccurrences(of: "v1.10", with: "v1.9")] {
      #expect(!UpdateController.isAllowed(version: "1.10.0", archive: URL(string: address), currentVersion: "1.0.0"))
    }
    for version in ["1.10.0-beta.1", "1.10.01", "1.10", "1.10.0/other"] {
      let other = URL(string: url.replacingOccurrences(of: "1.10.0", with: version))
      #expect(!UpdateController.isAllowed(version: version, archive: other, currentVersion: "1.0.0"))
    }
  }
}
