import AppKit
import SwiftUI
import InventoryIdentityCore

struct SettingsView: View {
  @ObservedObject var model: AppModel
  let updates: UpdateController
  private let windowSize: SettingsWindowSize?
  @State private var confirmReset = false
  @AppStorage(ProxyImageCapture.preferenceKey) private var showGlyphs = false
  @State private var showItemDetails: Bool

  init(model: AppModel, updates: UpdateController = UpdateController(), detailsExpanded: Bool = false,
    windowSize: SettingsWindowSize? = nil) {
    self.windowSize = windowSize
    self.model = model
    self.updates = updates
    _showItemDetails = State(initialValue: detailsExpanded)
  }

  private var needsSetup: Bool {
    !model.permissionGranted && model.layout.items.isEmpty && !model.recoveryRequired
  }

  var body: some View {
    VStack(spacing: 0) {
      Picker(L("Settings"), selection: $model.selectedTab) {
        Text(L("Layout")).tag(0)
        Text(L("Permissions")).tag(1)
        Text(L("General")).tag(2)
      }
      .pickerStyle(.segmented).labelsHidden().frame(width: 336).padding(.vertical, 14)
      Divider()
      Group {
        switch model.selectedTab {
        case 1: permissions
        case 2: general.disclosureGroupStyle(SettingsDisclosureStyle())
        default:
          if needsSetup { SettingsScrollView { welcome } } else { layout }
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      if model.recoveryRequired {
        HStack {
          Label(L("Layout recovery is required. Reset the saved layout to resume editing."), systemImage: "exclamationmark.triangle")
          Spacer()
          Button(L("Reset Layout…")) { confirmReset = true }.disabled(model.busy)
        }.padding(12).background(.quaternary)
      }
      if let message = model.message, model.permissionGranted || model.recoveryRequired || model.selectedTab != 0 {
        HStack(alignment: .top) {
          Image(systemName: "info.circle")
          Text(message).font(.callout).textSelection(.enabled).lineLimit(4).help(message)
          Spacer(minLength: 0)
        }.padding(12).background(.quaternary)
          .background(GeometryReader { proxy in
            Color.clear.preference(key: SettingsHeight.self, value: SettingsHeight(transient: proxy.size.height))
          })
      }
      if model.selectedTab != 0 || needsSetup {
        Divider()
        HStack {
          visibilityButton
          Spacer()
          refreshButton
          Button(L("Quit TrayNook")) { NSApp.terminate(nil) }
        }.padding(14)
      }
    }
    .frame(minWidth: 760, minHeight: SettingsWindowSize.minimumHeight)
    .background(GeometryReader { proxy in
      Color.clear.preference(key: SettingsHeight.self, value: SettingsHeight(root: proxy.size.height))
    })
    .onPreferenceChange(SettingsHeight.self) { size in windowSize?.update(size) }
    .background(Color(nsColor: .windowBackgroundColor))
    .alert(L("Reset saved layout?"), isPresented: $confirmReset) {
      Button(L("Cancel"), role: .cancel) {}
      Button(L("Reset Layout"), role: .destructive) { model.resetLayout() }
    } message: {
      Text(L("This deletes saved placements and order. All items will be revealed. Privacy permissions, Launch at Login, update settings, and downloaded updates are unchanged."))
    }
  }

  @ViewBuilder private var visibilityButton: some View {
    if let action = model.visibilityAction, action != .resume || model.permissionGranted {
      Button(action.title) { model.performVisibilityAction(action) }
        .disabled(action == .resume && !model.canApplyLayout)
        .help(action == .resume ? L("Apply Saved Layout") : L("Reveal every item and cancel any action in progress"))
    }
  }

  private var refreshButton: some View {
    Button(L("Refresh")) { model.refresh(invalidateIcons: true) }
      .disabled(model.busy || model.scanning || model.observingMenu)
  }

  private var welcome: some View {
    VStack(spacing: 14) {
      Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 76, height: 76).accessibilityHidden(true)
      Text(L("Organize your menu bar")).font(.title2.bold())
      Text(L("Keep essentials in sight, put occasional apps in the dropdown, and hide the rest."))
      Text(L("TrayNook uses Accessibility to move icons and open their menus. You decide where each icon goes."))
        .foregroundStyle(.secondary)
      Button(L("Allow Accessibility…")) { model.requestAccessibility() }
        .buttonStyle(.borderedProminent).controlSize(.large)
      Text(L("Screen Recording is optional. App icons work without it."))
        .font(.callout).foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 380).padding()
  }

  private var layout: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          Text(model.canEdit && model.visibilityAction != .resume ? L("Arrange icons") : L("Saved layout"))
            .font(.title2.weight(.semibold))
          Text(layoutHint).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        if model.busy || model.scanning { ProgressView().controlSize(.small) }
        if !model.deferredPlacements.requests.isEmpty {
          Button(model.deferredPlacements.paused ? L("Resume Moves") : L("Pause Moves")) {
            model.togglePlacementPause()
          }
        }
        if !model.permissionGranted {
          Button(L("Allow Accessibility…")) { model.requestAccessibility() }.buttonStyle(.borderedProminent)
        }
        visibilityButton
        Menu {
          refreshButton
          Button(L("Apply Saved Layout")) { model.applySavedLayout() }.disabled(!model.canApplyLayout)
          Button(L("Dropdown Settings…")) { model.selectedTab = 2 }
          Divider()
          Button(L("Move All to Menu Bar")) { model.restoreAll() }
            .disabled(!model.canEdit || model.hiddenKeys.isEmpty)
          Button(L("Reset Layout…"), role: .destructive) { confirmReset = true }.disabled(model.busy)
          Divider()
          Button(L("Quit TrayNook")) { NSApp.terminate(nil) }
        } label: {
          Image(systemName: "ellipsis").frame(width: 22)
        }
        .menuIndicator(.hidden).fixedSize().accessibilityLabel(L("More layout actions")).help(L("More layout actions"))
      }
      ScrollViewReader { proxy in
        SettingsScrollView {
          VStack(alignment: .leading, spacing: 12) {
            if let setup = model.nativeSetupMessage {
              HStack {
                Label(setup, systemImage: "arrow.left.and.right").font(.callout)
                Spacer()
                Button(L("Apply Saved Layout")) { model.applySavedLayout() }.disabled(!model.canApplyLayout)
              }
            }
            LayoutPreviewView(model: model, showAll: showItemDetails || !model.permissionGranted) { key in
              proxy.scrollTo(key)
            }
          }.padding(.horizontal, 2).padding(.vertical, 3)
        }
      }
      HStack(spacing: 10) {
        if model.permissionGranted {
          Toggle(isOn: $showItemDetails) {
            Text(L("Show system and offline items"))
          }
          .toggleStyle(.checkbox)
          .help(L("Include protected items and saved apps that aren’t running."))
        }
        Spacer()
        if model.permissionGranted && !model.recoveryRequired {
          Text(L("Changes save automatically.")).font(.callout).foregroundStyle(.secondary)
        }
        if model.undoManager.canUndo {
          Button(L("Undo")) { model.undoManager.undo() }
            .buttonStyle(.link).disabled(model.busy || model.observingMenu || model.recoveryRequired)
        }
        if model.undoManager.canRedo {
          Button(L("Redo")) { model.undoManager.redo() }
            .buttonStyle(.link).disabled(model.busy || model.observingMenu || model.recoveryRequired)
        }
      }
    }.padding(.horizontal, 26).padding(.vertical, 20)
  }

  private var layoutHint: String {
    if model.recoveryRequired { return L("Your saved layout could not be read.") }
    if !model.permissionGranted { return L("Allow Accessibility to edit your saved layout.") }
    if model.observingMenu { return L("Waiting for the app’s menu to close…") }
    if !model.pendingPlacementKeys.isEmpty { return L("Changes saved. Moving items in the menu bar…") }
    if model.busy { return L("Updating the menu bar…") }
    if let guidance = model.deferredPlacementGuidance { return guidance }
    if model.usingProtectedTimeouts { return L("Unresponsive apps stay visible. Editing resumes when they respond.") }
    if !model.scanComplete { return L("Checking menu-bar items…") }
    if let guidance = model.layoutVisibilityGuidance { return guidance }
    return L("Drag to reorder or choose a destination beside each app.")
  }

  private var permissions: some View {
    SettingsScrollView {
      VStack(alignment: .leading, spacing: 20) {
        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            Text(L("TrayNook uses Accessibility to move icons and open their menus. You decide where each icon goes."))
              .fixedSize(horizontal: false, vertical: true)
            HStack {
              if model.permissionGranted {
                Button(L("Open System Settings…")) { model.openAccessibilitySettings() }
              } else {
                Button(L("Allow Accessibility…")) { model.requestAccessibility() }.buttonStyle(.borderedProminent)
              }
            }
            if !model.permissionGranted {
              Text(L("In Privacy & Security → Accessibility, turn on TrayNook. Your icons will appear in Layout."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        } label: {
          permissionHeading(L("Accessibility"), granted: model.permissionGranted)
        }
        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            Text(L("Optional. Screen Recording enables menu-bar glyphs in the dropdown. Choose your preferred icons in General. Captured pixels stay in memory for this session only and are never saved."))
              .fixedSize(horizontal: false, vertical: true)
            HStack {
              if !model.screenRecordingGranted { Button(L("Grant Screen Recording…")) { model.requestScreenRecording() } }
              Button(L("Open System Settings…")) { model.openScreenRecordingSettings() }
            }
            if !model.screenRecordingGranted {
              Text(L("macOS applies Screen Recording after TrayNook is quit and reopened."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        } label: {
          permissionHeading(L("Screen Recording"), granted: model.screenRecordingGranted)
        }
      }.padding(24)
    }
  }

  private func permissionHeading(_ title: String, granted: Bool) -> some View {
    HStack {
      Label(title, systemImage: granted ? "checkmark.shield" : "hand.raised").font(.headline)
      Spacer()
      Text(granted ? L("Granted") : L("Not granted")).foregroundStyle(.secondary)
    }
  }

  private var general: some View {
    SettingsScrollView {
      VStack(alignment: .leading, spacing: 20) {
        GroupBox(L("Startup")) {
          Toggle(L("Launch at Login"), isOn: Binding(get: { model.loginEnabled }, set: { model.setLoginEnabled($0) }))
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        GroupBox(L("Dropdown appearance")) {
          VStack(alignment: .leading, spacing: 10) {
            Stepper(value: Binding(get: { model.layout.rowCapacity }, set: { model.setRowCapacity($0) }), in: 1...30) {
              Text(String(format: L("Controls per dropdown row: %d"), model.layout.rowCapacity))
            }.disabled(model.recoveryRequired || model.busy)
            Text(L("The settings button occupies the first slot. Rows wrap earlier on narrow displays."))
              .font(.callout).foregroundStyle(.secondary)
            Divider()
            Toggle(L("Show menu-bar glyphs instead of app icons in the dropdown"), isOn: $showGlyphs)
              .disabled(!model.screenRecordingGranted)
              .onChange(of: showGlyphs) { model.refreshProxyImages(showGlyphs: $0) }
            Text(L("App icons are used by default. Menu-bar glyphs show each item's appearance as last seen while it was visible."))
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.screenRecordingGranted {
              HStack {
                Text(L("Menu-bar glyphs require Screen Recording.")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(L("Review Permissions")) { model.selectedTab = 1 }
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        UpdateSettingsView(updates: updates)
        DisclosureGroup(L("Diagnostics")) {
          VStack(alignment: .leading, spacing: 10) {
            Text(L("Copies compatibility and recovery details, including affected-app bundle identifiers. No full app inventory, item labels, window titles, or images. Nothing is uploaded automatically."))
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(L("Copy Diagnostics")) { model.copyDiagnostics() }
            Link(L("Report a Problem…"), destination: URL(string: "https://github.com/TrayNook/traynook/issues/new")!)
            Text(L("Opens GitHub in your browser. Review any diagnostics before pasting them into a public issue."))
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        DisclosureGroup(L("About TrayNook")) {
          VStack(alignment: .leading, spacing: 12) {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
            Text("TrayNook \(version) (\(build))")
              .font(.headline)
            Text("© 2026 Suren Khorenyan · MIT License").font(.caption).foregroundStyle(.secondary)
            Text(L("TrayNook stores your layout, preferences, and verified update downloads locally. Update checks and downloads contact GitHub. No app inventory, item labels, or images are sent. TrayNook includes no analytics."))
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Text(L("To uninstall, turn off Launch at Login, quit TrayNook, and move the app to Trash. Quitting stops TrayNook from hiding menu-bar items. You can remove its Accessibility entry in System Settings."))
              .font(.callout).fixedSize(horizontal: false, vertical: true)
          }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
      }.padding(24)
    }
  }
}

/// The default macOS disclosure only activates its small triangle.
private struct SettingsDisclosureStyle: DisclosureGroupStyle {
  func makeBody(configuration: Configuration) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        configuration.isExpanded.toggle()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
            .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 10)
            .accessibilityHidden(true)
          configuration.label
        }
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(configuration.isExpanded ? L("Expanded") : L("Collapsed"))
      if configuration.isExpanded { configuration.content }
    }
  }
}

struct DropdownView: View {
  @ObservedObject var model: AppModel
  let maximumWidth: CGFloat
  private let presentation: UUID
  private let focusesSettings: Bool
  private let onDismiss: () -> Void

  init(model: AppModel, maximumWidth: CGFloat, focusesSettings: Bool = false,
    onDismiss: @escaping () -> Void = {}) {
    self.model = model
    self.maximumWidth = maximumWidth
    self.focusesSettings = focusesSettings
    self.onDismiss = onDismiss
    presentation = model.dropdownPresentation
  }

  @AppStorage(ProxyImageCapture.preferenceKey) private var showGlyphs = false
  @FocusState private var settingsFocused: Bool
  @AccessibilityFocusState private var settingsAccessibilityFocused: Bool

  static func columnCount(rowCapacity: Int, controlCount: Int, maximumWidth: CGFloat) -> Int {
    max(1, min(rowCapacity, controlCount, Int((maximumWidth - 24) / 44)))
  }
  static func contentWidth(columns: Int, hasFooter: Bool) -> CGFloat {
    max(hasFooter ? 180 : 0, CGFloat(columns * 44 + 20))
  }

  var body: some View {
    let selections = model.dropdownSelections(for: presentation)
    let controlCount = selections.count + 1
    let columns = Self.columnCount(rowCapacity: model.layout.rowCapacity,
      controlCount: controlCount, maximumWidth: maximumWidth)
    let rows = (controlCount + columns - 1) / columns
    let gridHeight = CGFloat(rows * 34 + (rows - 1) * 8 + 4)
    let guidance = model.dropdownGuidance
    return VStack(alignment: .leading, spacing: 10) {
      ScrollView {
        grid(selections, columns: columns)
      }.frame(height: min(300, gridHeight))
      if let guidance {
        Text(guidance).font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(12)
    .frame(width: Self.contentWidth(columns: columns, hasFooter: guidance != nil))
    .onExitCommand {
      if presentation == model.dropdownPresentation { onDismiss() }
    }
  }

  private func grid(_ selections: [AppModel.DropdownSelection], columns: Int) -> some View {
    let refreshGlyphs = showGlyphs && model.screenRecordingGranted
      && selections.contains { $0.item.observation.isOnscreen == true }
    return LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 8), count: columns), alignment: .center, spacing: 8) {
      Button {
        if presentation == model.dropdownPresentation { model.showSettings?() }
      } label: {
        Image(systemName: "gearshape").font(.system(size: 21)).frame(width: 34, height: 34)
      }.help(L("Open Settings")).accessibilityLabel(L("Open Settings"))
        .focused($settingsFocused)
        .accessibilityFocused($settingsAccessibilityFocused)
        .task {
          guard focusesSettings else { return }
          settingsFocused = true
          settingsAccessibilityFocused = true
        }
      ForEach(selections) { selection in
        let item = selection.item
        let key = item.identity.persistentKey ?? ""
        let name = model.name(for: key)
        let enabled = model.canActivate(selection)
        let captured = showGlyphs ? model.proxyImages[key] : nil
        Button { model.activate(selection) } label: {
          proxy(key, captured: captured)
            .contentShape(Rectangle())
            .overlay {
              if model.activeProxyKey == key {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
              }
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .help(captured != nil && item.observation.isOnscreen != true
          ? name + " — " + L("as last seen in the menu bar") : name)
        .accessibilityLabel(name)
        .contextMenu {
          if NativeMenuBarController.Activation.inPlace.action(in: item.observation.actions) != nil {
            Button(L("Open Without Showing Icon")) { model.activate(selection, activation: .inPlace) }
              .disabled(!enabled)
          }
          if NativeMenuBarController.Activation.secondary.action(in: item.observation.actions) != nil {
            Button(L("Open Secondary Menu")) { model.activate(selection, activation: .secondary) }
              .disabled(!enabled)
          }
          Button(L("Open with Mouse")) { model.activate(selection, activation: .mouse) }
            .disabled(!enabled)
          Button(L("Open Secondary Menu with Mouse")) { model.activate(selection, activation: .secondaryMouse) }
            .disabled(!enabled)
        }
      }
    }.buttonStyle(DropdownButtonStyle()).padding(2)
    .task(id: refreshGlyphs) {
      guard refreshGlyphs else { return }
      while !Task.isCancelled && presentation == model.dropdownPresentation {
        model.refreshProxyImages()
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  /// The app icon by default: large and recognizable. The item's last onscreen
  /// menu-bar pixels (Screen Recording) only when the user prefers them.
  @ViewBuilder private func proxy(_ key: String, captured: ProxyImage?) -> some View {
    if let captured {
      // Template glyphs follow the menu bar label color. Wide text scales to the fixed cell.
      Image(nsImage: captured.image)
        .renderingMode(captured.image.isTemplate ? .template : .original)
        .resizable().aspectRatio(contentMode: .fit)
        .foregroundStyle(Color.primary)
        .frame(maxWidth: 30, maxHeight: 22)
        .frame(width: 34, height: 34)
    } else {
      Image(nsImage: model.icon(for: key)).resizable().frame(width: 26, height: 26).padding(4)
    }
  }
}

private struct DropdownButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .background(configuration.isPressed ? Color.accentColor.opacity(0.25) : .clear,
        in: RoundedRectangle(cornerRadius: 6))
  }
}
