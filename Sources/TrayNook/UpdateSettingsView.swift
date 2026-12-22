import SwiftUI

struct UpdateSettingsView: View {
  @ObservedObject var updates: UpdateController

  var body: some View {
    GroupBox(L("Updates")) {
      VStack(alignment: .leading, spacing: 10) {
        if updates.isAvailable {
          HStack {
            Toggle(L("Check for updates automatically"), isOn: $updates.checkAutomatically)
            Spacer()
            Button(L("Check Now")) { updates.checkNow() }
              .disabled(!updates.canCheckForUpdates)
          }
          Toggle(L("Automatically download and install updates"), isOn: $updates.automaticallyInstall)
            .disabled(!updates.allowsAutomaticUpdates)
          Text(L("Automatic updates can install when you quit TrayNook. macOS may ask you to allow Accessibility again."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
          Text(L("Updates are unavailable in this build."))
            .font(.callout).foregroundStyle(.secondary)
          Link(L("Download the Latest Release…"), destination: URL(string: "https://github.com/TrayNook/traynook/releases/latest")!)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
    }
  }
}
