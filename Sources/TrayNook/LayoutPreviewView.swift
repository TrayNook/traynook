import AppKit
import SwiftUI

/// Observed menu-bar order and saved homes; dragging edits a local draft until the drop.
struct LayoutPreviewView: View {
  @ObservedObject var model: AppModel
  @StateObject private var drag = PreviewDragSession()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.layoutDirection) private var layoutDirection
  @State private var availableWidth: CGFloat = 650
  @State private var iconFrames: [String: CGRect] = [:]
  @State private var zoneFrames: [Placement: CGRect] = [:]

  init(model: AppModel, drag: PreviewDragSession = PreviewDragSession()) {
    self.model = model
    _drag = StateObject(wrappedValue: drag)
  }

  private var layout: SavedLayout { drag.draft ?? model.previewLayout }
  private func displayedPlacement(_ saved: SavedItem) -> Placement? {
    guard let live = model.liveItem(saved.id) else { return nil }
    return model.isManageable(live) ? saved.placement : .menuBar
  }

  func items(in placement: Placement) -> [SavedItem] {
    layout.items.filter { displayedPlacement($0) == placement }
  }

  var body: some View {
    let layout = self.layout
    var lanes: [Placement: [SavedItem]] = [:]
    for saved in layout.items {
      if let zone = displayedPlacement(saved) { lanes[zone, default: []].append(saved) }
    }
    let dropdownItems = lanes[.dropdown] ?? []
    let controlCount = max(dropdownItems.count, model.dropdownItems.count) + 1
    let columns = DropdownView.columnCount(rowCapacity: layout.rowCapacity,
      controlCount: controlCount, maximumWidth: min(700, availableWidth - 88))
    let rows = (controlCount + columns - 1) / columns
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Layout preview")).font(.headline)
        Spacer()
        Stepper(value: Binding(get: { model.layout.rowCapacity }, set: { model.setRowCapacity($0) }), in: 1...30) {
          Text(L("Controls per dropdown row") + ": \(model.layout.rowCapacity)").font(.caption)
        }
        .fixedSize().disabled(model.recoveryRequired || model.busy || drag.key != nil)
        .help(L("The settings button occupies the first slot. Rows wrap earlier on narrow displays."))
      }
      if model.usingProtectedTimeouts {
        Text(L("Unresponsive apps stay visible. Editing resumes when they respond."))
          .font(.caption).foregroundStyle(.secondary)
      } else if !model.permissionGranted || !model.scanComplete {
        Text(L("Waiting for a fresh inventory")).font(.caption).foregroundStyle(.secondary)
      }
      menuBar(lanes[.menuBar] ?? [])
      dropdown(dropdownItems, columns: columns, height: min(176, CGFloat(rows * 44 + 28)))
      alwaysHidden(lanes[.alwaysHidden] ?? [])
      VStack(alignment: .leading, spacing: 4) {
        Text(L("Drag icons to reorder or move between zones. Escape cancels."))
        Text(L("Menu Bar follows observed order. Hidden sections show saved placements."))
          .fixedSize(horizontal: false, vertical: true)
      }
      .font(.caption).foregroundStyle(.secondary)
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    .background(PreviewDragSurface(session: drag))
    .coordinateSpace(name: "preview-drag")
    .overlay(alignment: .topLeading) {
      if let image = drag.image, drag.key != nil {
        PreviewFloatingIcon(pointer: drag.pointer, image: image)
      }
    }
    .accessibilityIdentifier("layout-preview")
    .animation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.85), value: drag.draft)
    .onPreferenceChange(PreviewIconFrames.self) { iconFrames = $0 }
    .onPreferenceChange(PreviewZoneFrames.self) { zoneFrames = $0 }
    .onChange(of: model.layout) { _ in drag.cancel() }
    .onChange(of: model.menuBarPreviewOrder) { _ in drag.cancel() }
    .onChange(of: model.canEdit) { editable in if !editable { drag.cancel() } }
    .onDisappear { drag.cancel() }
  }

  private func menuBar(_ items: [SavedItem]) -> some View {
    let launcherIndex = model.menuBarPreviewOrder?.launcherIndex(in: items.map(\.id)) ?? items.endIndex
    return HStack(spacing: 12) {
      Text(L("Menu Bar")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
      Spacer(minLength: 0)
      ScrollView(.horizontal) {
        HStack(spacing: 4) {
          ForEach(items[..<launcherIndex]) { item in previewIcon(item, in: .menuBar, size: 20, cell: 32) }
          Image(systemName: "tray.full").font(.system(size: 20))
            .frame(width: 32, height: 30)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityLabel(L("TrayNook launcher preview"))
          ForEach(items[launcherIndex...]) { item in previewIcon(item, in: .menuBar, size: 20, cell: 32) }
        }
        .padding(.vertical, 3)
      }
      .frame(width: min(CGFloat((items.count + 1) * 36), max(32, availableWidth - 100)))
      .scrollIndicators(.hidden)
      // The physical menu-bar order is left-to-right in every interface language.
      .environment(\.layoutDirection, .leftToRight)
    }
    .padding(.horizontal, 12).padding(.vertical, 6)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    .modifier(PreviewDropZone(placement: .menuBar, drag: drag))
  }

  private func dropdown(_ items: [SavedItem], columns: Int, height: CGFloat) -> some View {
    GeometryReader { geometry in
      HStack(alignment: .top) {
        Text(L("Dropdown")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
          .padding(.top, 17)
        Spacer(minLength: 12)
        ScrollView {
          LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 8), count: columns),
            alignment: .center, spacing: 8) {
            Image(systemName: "gearshape").font(.system(size: 21)).frame(width: 36, height: 36)
              .accessibilityLabel(L("Settings preview"))
            ForEach(items) { item in
              previewIcon(item, in: .dropdown, size: 26, cell: 36)
            }
          }.padding(12)
        }
        .frame(width: DropdownView.contentWidth(columns: columns, hasFooter: false))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(nsColor: .separatorColor).opacity(0.35)))
      }
      .modifier(PreviewDropZone(placement: .dropdown, drag: drag, outlineAtRest: false))
      .onAppear { availableWidth = geometry.size.width }
      .onChange(of: geometry.size.width) { width in availableWidth = width }
    }
    .frame(height: height)
  }

  private func alwaysHidden(_ items: [SavedItem]) -> some View {
    HStack(spacing: 10) {
      Label(L("Always Hidden"), systemImage: "eye.slash").font(.caption).foregroundStyle(.secondary)
        .help(L("Kept out of the menu bar and dropdown until you choose Show Items."))
      ScrollView(.horizontal) {
        HStack(spacing: 4) {
          ForEach(items) { item in previewIcon(item, in: .alwaysHidden, size: 26, cell: 32) }
          if items.isEmpty {
            Text(L("No items")).font(.caption).foregroundStyle(.tertiary)
          }
        }
      }.scrollIndicators(.hidden)
    }
    .frame(minHeight: 36)
    .padding(.horizontal, 4)
    .modifier(PreviewDropZone(placement: .alwaysHidden, drag: drag, outlineAtRest: false))
  }

  private func insertionKey(at point: CGPoint, in placement: Placement) -> String? {
    let candidates = items(in: placement).filter { $0.id != drag.key && $0.placement == placement }
      .compactMap { item in iconFrames[item.id].map { (key: item.id, frame: $0) } }
    return PreviewDropTarget.insertionKey(at: point, items: candidates,
      rightToLeft: placement != .menuBar && layoutDirection == .rightToLeft)
  }

  private func previewIcon(_ item: SavedItem, in placement: Placement, size: CGFloat, cell: CGFloat) -> some View {
    let protected = model.liveItem(item.id).map { !model.isManageable($0) } ?? true
    let image = model.icon(for: item.id)
    let name = model.name(for: item.id)
    let help = name + " — " + (protected ? L("Protected — kept visible") : item.placement.title)
      + (protected ? "" : " — " + L("Drag to reorder or move"))
    return Image(nsImage: image).resizable().frame(width: size, height: size)
      .overlay(alignment: .bottomTrailing) {
        if protected {
          Image(systemName: "lock.fill").font(.system(size: 8))
            .padding(2).background(.background, in: Circle()).offset(x: 5, y: 3)
        }
      }
      .frame(width: cell, height: 36)
      .opacity(drag.key == item.id ? 0 : 1)
      .background {
        if drag.key == item.id {
          RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
        }
      }
      .background(GeometryReader { geometry in
        Color.clear.preference(key: PreviewIconFrames.self,
          value: [item.id: geometry.frame(in: .named("preview-drag"))])
      })
      .overlay {
        if !protected && model.canEdit {
          PreviewDragSource(key: item.id, toolTip: help) { down, event in
            guard model.canEdit, let original = model.liveItem(item.id), let frame = iconFrames[item.id] else { return }
            guard drag.begin(item.id, layout: model.previewLayout, commit: { key, zone, anchor in
              guard let current = model.liveItem(key),
                NativeMenuBarController.preservesSourceIdentity(original: original, current: current) else { return false }
              return model.commitPreviewMove(key, to: zone, before: anchor, usingDisplayedOrder: true)
            }) else { return }
            _ = drag.track(from: down, event: event, image: image, cell: frame) { point in
              if let zone = Placement.allCases.first(where: { zoneFrames[$0]?.contains(point) == true }) {
                drag.move(to: zone, before: insertionKey(at: point, in: zone))
              } else if let zone = drag.hoveredZone { drag.leave(zone) }
            }
          }
        }
      }
      .help(help)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(name + " — "
        + (protected ? Placement.menuBar.title : item.placement.title) + " — " + L("Preview"))
  }
}

private struct PreviewIconFrames: PreferenceKey {
  static let defaultValue: [String: CGRect] = [:]
  static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

private struct PreviewZoneFrames: PreferenceKey {
  static let defaultValue: [Placement: CGRect] = [:]
  static func reduce(value: inout [Placement: CGRect], nextValue: () -> [Placement: CGRect]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

private struct PreviewDropZone: ViewModifier {
  let placement: Placement
  @ObservedObject var drag: PreviewDragSession
  var outlineAtRest = true

  func body(content: Content) -> some View {
    content
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(
        drag.key != nil && drag.hoveredZone == placement ? Color.accentColor
          : (outlineAtRest ? Color(nsColor: .separatorColor).opacity(0.35) : .clear),
        lineWidth: drag.key != nil && drag.hoveredZone == placement ? 2 : 1).allowsHitTesting(false))
      .background(GeometryReader { geometry in
        Color.clear.preference(key: PreviewZoneFrames.self,
          value: [placement: geometry.frame(in: .named("preview-drag"))])
      })
  }
}
