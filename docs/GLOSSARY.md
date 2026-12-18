# TrayNook glossary

## Menu bar and dropdown

- **Source item** — a menu-bar item owned by macOS or another app.
- **Launcher** — TrayNook's own menu-bar icon. Click it to open the dropdown.
- **Proxy** — a dropdown button representing a source item. By default it
  shows the app icon. With Screen Recording and glyphs enabled it can show
  the last menu-bar image captured during this session.
- **Interaction handoff** — TrayNook temporarily moves the selected source
  item into view so its owner can open the real menu. The menu appears at
  that item's temporary position. See [ADR 0007](adr/0007-use-proxies-and-native-interaction-handoff.md).
- **Row capacity** — the preferred maximum number of controls per dropdown
  row, from 1 to 30. The default is 10. The gear takes the first slot and a
  narrow display can force an earlier wrap.

## Layout

- **Placement** — where an item belongs. **Menu Bar** keeps it visible,
  **Dropdown** gives it a proxy, and **Always Hidden** hides it from both.
  The source app continues running in all three cases.
- **Desired layout** — the placements and order saved in Settings.
- **Inventory** — the items TrayNook can currently discover. Their positions
  form the **observed layout**, which may differ from the saved layout while
  a move is pending or when macOS refuses a move.
- **Protected item** — a system control or other item TrayNook cannot safely
  manage. It stays visible. An offline item is a saved item that is absent
  from the current inventory.
