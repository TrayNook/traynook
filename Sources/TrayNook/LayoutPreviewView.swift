import AppKit
import SwiftUI

/// The preview keeps the physical menu bar order and shows saved destinations for hidden apps.
struct LayoutPreviewView: View {
  @ObservedObject var model: AppModel
  private let showAll: Bool
  private let scrollTo: (String) -> Void
  @StateObject private var savedReorder = DetailReorderSession()
  @StateObject private var drag: PreviewDragSession
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.layoutDirection) private var layoutDirection
  @State private var iconFrames: [String: CGRect] = [:]
  @State private var zoneFrames: [Placement: CGRect] = [:]
  @State private var selection: String?
  @FocusState private var focused: String?

  init(model: AppModel, showAll: Bool = false, drag: PreviewDragSession = PreviewDragSession(),
    scrollTo: @escaping (String) -> Void = { _ in }) {
    self.scrollTo = scrollTo
    self.model = model
    self.showAll = showAll
    _drag = StateObject(wrappedValue: drag)
  }

  private var layout: SavedLayout {
    if let draft = drag.draft { return draft }
    let current = model.previewLayout
    if let order = savedReorder.order { return current.reordering(order) ?? current }
    return current
  }

  private var dragging: Bool { drag.key != nil || savedReorder.key != nil }

  private func displayedPlacement(_ saved: SavedItem) -> Placement? {
    guard let live = model.liveItem(saved.id) else { return nil }
    return model.isManageable(live) ? saved.placement : .menuBar
  }

  func items(in placement: Placement) -> [SavedItem] {
    layout.items.filter { displayedPlacement($0) == placement }
  }

  /// Keep one list in saved order. Revealing system and offline rows never duplicates an app.
  private var sections: [Placement: [SavedItem]] {
    var result: [Placement: [SavedItem]] = [:]
    for item in layout.items {
      let destination = displayedPlacement(item)
      guard showAll || (destination != nil && !item.id.hasPrefix("com.apple.")) else { continue }
      result[destination ?? item.placement, default: []].append(item)
    }
    return result
  }

  func rows(in placement: Placement) -> [SavedItem] { sections[placement] ?? [] }

  var body: some View {
    let rows = sections
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Placement.allCases) { zone in
        if zone != .menuBar { Divider() }
        section(zone, rows: rows[zone] ?? [])
      }
    }
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
    .background(PreviewDragSurface(session: drag) { direction in
      guard let selection, let item = model.layout.items.first(where: { $0.id == selection }) else { return false }
      if let direction {
        step(selection, in: item.placement, direction: direction)
      } else {
        self.selection = nil
      }
      return true
    })
    .coordinateSpace(name: "preview-drag")
    .overlay(alignment: .topLeading) {
      if let image = drag.image, drag.key != nil {
        PreviewFloatingIcon(pointer: drag.pointer, image: image)
      }
    }
    .accessibilityIdentifier("layout-preview")
    .preference(key: SettingsHeight.self, value: SettingsHeight(dragging: dragging))
    .animation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.85), value: drag.draft)
    .onPreferenceChange(PreviewFrames<String>.self) { iconFrames = $0 }
    .onPreferenceChange(PreviewFrames<Placement>.self) { zoneFrames = $0 }
    .onChange(of: model.layout) { layout in
      cancelDrag()
      if let selection, !layout.items.contains(where: { $0.id == selection }) { self.selection = nil }
    }
    .onChange(of: model.menuBarPreviewOrder) { _ in cancelDrag() }
    .onChange(of: model.canEdit) { editable in if !editable { cancelDrag() } }
    .onChange(of: showAll) { _ in cancelDrag() }
    .onDisappear { cancelDrag() }
  }

  private func cancelDrag() {
    drag.cancel()
    savedReorder.cancel()
  }

  private func section(_ zone: Placement, rows: [SavedItem]) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 7) {
        Image(systemName: zone == .menuBar ? "menubar.rectangle" : zone == .dropdown ? "tray" : "eye.slash")
          .foregroundStyle(.secondary).frame(width: 14).accessibilityHidden(true)
        Text(zone.title).font(.headline)
        Text("\(rows.count)").foregroundStyle(.secondary).monospacedDigit()
        Spacer()
        if let selection, rows.contains(where: { $0.id == selection }), model.canEdit && !dragging {
          Text(L("↑ ↓ Reorder    ← → Move")).font(.callout).foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 8).padding(.bottom, 5)
      if rows.isEmpty {
        Text(model.canEdit ? L("Drop an app here") : L("No items"))
          .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8).frame(minHeight: 34)
      }
      if showAll && zone == .menuBar {
        let launcher = model.menuBarPreviewOrder?.launcherIndex(in: rows.map(\.id)) ?? rows.endIndex
        ForEach(rows[..<launcher]) { row($0, in: zone) }
        HStack(spacing: 10) {
          Image(systemName: "lock").frame(width: 14)
          Image(systemName: "tray.full").font(.system(size: 18)).frame(width: 24)
          Text(L("TrayNook"))
          Spacer()
          Text(L("TrayNook stays here")).font(.callout)
        }
        .foregroundStyle(.secondary).padding(.horizontal, 8).frame(minHeight: 36)
        .accessibilityElement(children: .combine)
        ForEach(rows[launcher...]) { row($0, in: zone) }
      } else {
        ForEach(rows) { row($0, in: zone) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 10).padding(.vertical, 10)
    .modifier(PreviewDropZone(placement: zone, drag: drag))
  }

  private func move(_ key: String, _ move: PreviewMove) {
    guard !dragging, model.commitPreviewMove(key, to: move.destination,
      before: move.before, usingDisplayedOrder: true) else { return }
    selection = key
    // A cross-section move replaces its source row. Retain the stable keyboard
    // responder even while native placement temporarily disables row focus.
    if let target = drag.keyboardTarget { target.window?.makeFirstResponder(target) }
    Task { @MainActor in
      await Task.yield()
      guard selection == key, !dragging else { return }
      scrollTo(key)
    }
  }

  private func step(_ key: String, in zone: Placement, direction: MoveCommandDirection) {
    let keys = items(in: zone).filter { model.canChoosePlacement(for: $0) }.map(\.id)
    guard let change = PreviewMove.step(direction, id: key, from: zone, order: keys,
      rightToLeft: layoutDirection == .rightToLeft) else { return }
    move(key, change)
  }

  private func insertionKey(at point: CGPoint, in placement: Placement) -> String? {
    let candidates = layout.items.lazy.filter {
      $0.placement == placement && $0.id != drag.key && displayedPlacement($0) == placement
    }.compactMap { item in iconFrames[item.id].map { (key: item.id, frame: $0) } }
    return PreviewDropTarget.insertionKey(at: point, items: candidates)
  }

  private func row(_ item: SavedItem, in zone: Placement) -> some View {
    let live = model.liveItem(item.id) != nil
    let movable = model.canChoosePlacement(for: item)
    let name = model.name(for: item.id)
    let title = PreviewLabel.title(for: item.id, name: name)
    let selected = selection == item.id && !dragging
    let pending = model.placementIsPending(item.id)
    let deferred = model.deferredPlacements.requests[item.id] != nil
    let mismatch = model.placementMismatch(item)
    let status = model.status(for: item)
    let help = name + " — " + status
    let select = {
      selection = selected ? nil : item.id
      if let target = drag.keyboardTarget { target.window?.makeFirstResponder(target) }
    }
    return HStack(spacing: 10) {
      HStack(spacing: 10) {
        Image(systemName: movable ? "line.3.horizontal" : "lock")
          .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 14)
        Image(nsImage: model.icon(for: item.id)).resizable().scaledToFit().frame(width: 24, height: 24)
          .opacity(live ? 1 : 0.6)
        Text(verbatim: title).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
      }
      .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
      .contentShape(Rectangle())
      .accessibilityElement(children: .combine)
      .accessibilityLabel(help)
      .help(help)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .overlay {
        if movable && model.canEdit {
          if live {
            dragSource(item, help: help, select: select)
          } else {
            Color.clear.contentShape(Rectangle())
              .gesture(savedDrag(item, in: zone)).help(L("Drag to reorder"))
          }
        }
      }
      .focusable(live && movable && model.canEdit)
      .focused($focused, equals: item.id)
      .onMoveCommand { step(item.id, in: zone, direction: $0) }
      .onExitCommand { selection = nil; focused = nil }
      if !live || !movable || mismatch || pending || deferred || model.isClipped(item) {
        Text(status).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if !live {
        Button(L("Forget")) { model.forget(item.id) }
          .disabled(!model.canForget(item.id) || dragging)
      } else if pending {
        ProgressView().controlSize(.small).accessibilityLabel(status)
      } else if (mismatch || deferred) && model.canRetryIndividualPlacement {
        Button(L("Retry")) { model.retryPlacement(item.id) }
          .disabled(dragging || !model.canEditPlacement(item.id))
          .accessibilityLabel(L("Retry") + " " + name)
      }
      if movable {
        RowPlacementPicker(model: model, item: item, name: name,
          enabled: model.canEditPlacement(item.id) && !dragging).equatable()
      }
    }
    .padding(.horizontal, 8)
    .modifier(PreviewRowHighlight(selected: selected, dragged: drag.key == item.id, canHover: !dragging && movable))
    .background(GeometryReader { geometry in
      Color.clear.preference(key: PreviewFrames<String>.self,
        value: [item.id: geometry.frame(in: .named("preview-drag"))])
    })
    .modifier(DetailReorderRow(pointer: savedReorder.pointer, dragged: savedReorder.key == item.id))
    .id(item.id)
  }

  /// Saved apps have no live menu-bar target. Reorder only their section without a native move.
  private func savedDrag(_ item: SavedItem, in zone: Placement) -> some Gesture {
    DragGesture(minimumDistance: 3, coordinateSpace: .global)
      .onChanged { value in
        guard model.canEdit, drag.key == nil, model.liveItem(item.id) == nil else { savedReorder.cancel(); return }
        if savedReorder.key == nil {
          let lane = rows(in: zone).filter { model.canChoosePlacement(for: $0) }
          guard savedReorder.begin(item.id, layout: model.layout, lane: lane, rowHeights: iconFrames.mapValues(\.height),
            rowSpacing: 0, commit: { model.setOrder($0, undoable: true) }) else { return }
        }
        savedReorder.track(surface: drag.keyboardTarget, translation: value.translation.height)
      }
      .onEnded { _ in
        guard model.canEdit && model.liveItem(item.id) == nil else { savedReorder.cancel(); return }
        savedReorder.finish(currentLayout: model.layout)
      }
  }

  private func dragSource(_ item: SavedItem, help: String, select: @escaping () -> Void) -> some View {
    PreviewDragSource(key: item.id, toolTip: help, select: select) { down, event in
      guard model.canEdit, !dragging, let original = model.liveItem(item.id) else { return }
      guard drag.begin(item.id, layout: model.previewLayout, commit: { key, zone, anchor in
        guard let current = model.liveItem(key),
          NativeMenuBarController.preservesSourceIdentity(original: original, current: current),
          model.commitPreviewMove(key, to: zone, before: anchor, usingDisplayedOrder: true) else { return false }
        selection = key
        return true
      }) else { return }
      _ = drag.track(from: down, event: event, image: model.icon(for: item.id)) { point in
        if let zone = Placement.allCases.first(where: { zoneFrames[$0]?.contains(point) == true }) {
          drag.move(to: zone, before: insertionKey(at: point, in: zone))
        } else if let zone = drag.hoveredZone { drag.leave(zone) }
      }
    }.accessibilityHidden(true)
  }
}

// Keep pointer entry and exit local to a row instead of rebuilding all sections.
private struct PreviewRowHighlight: ViewModifier {
  let selected: Bool
  let dragged: Bool
  let canHover: Bool
  @State private var hovered = false

  func body(content: Content) -> some View {
    content.background {
      let shape = RoundedRectangle(cornerRadius: 6)
      if dragged || selected {
        shape.fill(Color.accentColor.opacity(0.12))
          .overlay(shape.strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: selected ? [] : [3, 2])))
      } else if hovered && canHover {
        shape.fill(.quaternary)
      }
    }.onHover { hovered = $0 }
  }
}

/// A pointer crossing another row shouldn't rebuild every native pop-up button.
private struct RowPlacementPicker: View, Equatable {
  let model: AppModel
  let item: SavedItem
  let name: String
  let enabled: Bool

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.model === rhs.model && lhs.item == rhs.item && lhs.name == rhs.name && lhs.enabled == rhs.enabled
  }

  var body: some View {
    Picker(L("Placement") + ": " + name, selection: Binding(get: { item.placement }, set: { placement in
      if enabled { model.setPlacement(item.id, placement) }
    })) {
      ForEach(Placement.allCases) { Text($0.title).tag($0) }
    }
    .labelsHidden().frame(width: 152)
    .disabled(!enabled)
  }
}

private struct PreviewFrames<Key: Hashable>: PreferenceKey {
  static var defaultValue: [Key: CGRect] { [:] }
  static func reduce(value: inout [Key: CGRect], nextValue: () -> [Key: CGRect]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

private struct PreviewDropZone: ViewModifier {
  let placement: Placement
  @ObservedObject var drag: PreviewDragSession

  func body(content: Content) -> some View {
    content
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(
        drag.key != nil && drag.hoveredZone == placement ? Color.accentColor
          : .clear,
        lineWidth: drag.key != nil && drag.hoveredZone == placement ? 2 : 1).allowsHitTesting(false))
      .background(GeometryReader { geometry in
        Color.clear.preference(key: PreviewFrames<Placement>.self,
          value: [placement: geometry.frame(in: .named("preview-drag"))])
      })
  }
}
