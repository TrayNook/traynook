export const originalItems = ['blue', 'pink', 'spotify', 'discord', 'plane'];

// Match DropdownView.columnCount: the gear uses the first slot and the
// viewport may force an earlier wrap than the saved row capacity.
export function columnsFor(itemCount, capacity, availableWidth, slotWidth) {
  return Math.max(1, Math.min(itemCount + 1, capacity, Math.floor(availableWidth / slotWidth)));
}

// Opening an app temporarily reveals just that icon, without editing its home.
export function visibleApps(layout, active) {
  if (active && layout.dropdown.includes(active)) return [...layout.menu, active];
  return layout.menu;
}

// Keep the arrow on the launcher even when the panel hits the screen edge.
export function positionPanel(anchor, width, desktopWidth) {
  const left = Math.max(8, Math.min(anchor - width / 2, desktopWidth - width - 8));
  return { left, arrow: anchor - left };
}
