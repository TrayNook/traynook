# TrayNook 1.1.1

- Clicking an app in the dropdown shows its icon beside TrayNook and opens its normal menu or panel. Other hidden icons stay hidden.
- Fixed keyboard focus staying with TrayNook after you dismissed an app’s menu.
- Fixed the dropdown ignoring the first Accessibility press after TrayNook started in the background.
- Fixed a brief reveal of all hidden icons when you opened and closed two app menus in quick succession.
- Right-click an app and choose **Open Without Showing Icon** to use its action in place. If its menu starts with a verified Show or Open command for that app, this option opens the app window directly.
- Fixed a recurring “Couldn’t verify this icon” error when macOS reports a hidden icon as visible, including apps with multiple icons and setups with multiple displays.
- Fixed dropdown icons becoming disabled after reconnecting a display with a different menu bar height.
- TrayNook waits to hide the icon while you’re working in the app, so a pause before pressing Return won’t take focus away from the editor.
- An unresponsive app with a hidden or clipped menu bar icon no longer blocks dropdown clicks on other verified icons.
- Fixed a layout retry that could leave hidden icons visible on a second display.
- After Stop and Show All or Keep All Visible, icons stay visible while you edit placements, undo or redo changes, or open the dropdown. Choose Resume Layout or Apply Saved Layout to hide them again.
- TrayNook now explains when opening the dropdown will restore your layout. Stopping a move clears outdated instructions and prevents the canceled move from reopening Settings.
- The dropdown clears an interruption warning once the icon is back in place. If the menu couldn’t open, it tells you when you can try again.
- If the menu bar is too crowded to show the TrayNook icon, automatic layout restoration waits until the icon is visible again.
- When you reorder icons, a neighboring icon is less likely to pop into view and interrupt the move.
- When an app briefly stops responding, TrayNook can restore your layout and let you edit it again sooner.
- TrayNook rechecks the menu bar when a Control Center indicator appears or disappears, reducing unexpected reveals.
- TrayNook skips unnecessary menu bar scans and keeps cached icons when unrelated background helpers start or quit.
