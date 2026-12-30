---
status: accepted
---

# Use Proxy Items and native Interaction Handoff

The dropdown displays a proxy for each selected status item. The source
application owns its menu, popover or window and decides where to place it.
TrayNook uses the same rule for every app. A normal click temporarily
moves the selected icon beside the launcher if needed. Other hidden
items stay behind the separator. An attached menu can open outside the
display if the source remains hidden.

TrayNook verifies the return slot, available space and source window before
moving the icon. It verifies the visible landing and sends one advertised
Accessibility action to the icon. A primary click prefers `AXPress` and
accepts `AXShowMenu` when `AXPress` is absent. A secondary menu request
requires `AXShowMenu`. The two explicit mouse commands use the same
handoff and verify the pointer target before clicking. If there is no
safe position, the handoff stops. Showing all items remains a separate action.

The dropdown borrows keyboard focus from the foreground app. On selection,
return focus as the dropdown closes, before sending the native action.
Only yield to the saved app if it is still running and visible and TrayNook
still owns focus. A later icon return must leave focus alone, since the user
may have opened a window or switched apps while the menu was open.

An app can open its menu while the Accessibility call times out. Once
delivery starts, never retry or switch to mouse input automatically.
Return the item after dismissal when the user has finished interacting
with the app. A delayed return must avoid taking focus from an editor.

**Open Without Showing Icon** opts into direct activation at the current
position. Only this choice can substitute an enabled first command titled
exactly `Show <app name>` or `Open <app name>` for pressing the hidden icon.
Recheck the owner, menu, command and title before delivery. If the command
succeeds and focus has stayed put, bring the owner forward immediately.
