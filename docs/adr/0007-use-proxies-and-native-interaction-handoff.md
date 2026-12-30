---
status: accepted
---

# Use Proxy Items and native Interaction Handoff

The dropdown displays a proxy for each selected status item. The source
application owns its menu, popover or window and decides where to place it.
TrayNook uses the same rule for every app. It verifies the source in place
and sends one advertised Accessibility action. A primary click prefers
`AXPress` and accepts `AXShowMenu` when `AXPress` is absent. A secondary
menu request requires `AXShowMenu`.

An attached menu can open entirely offscreen even when Accessibility reports
success. For a hidden icon with a closed menu, a primary press can use its
first command when it is an enabled leaf titled exactly `Show <app name>`
or `Open <app name>`. Check the owner, menu, command and title again before
delivery. If the command succeeds and focus has stayed put, bring the owner
forward immediately. Other commands and secondary actions keep their normal
behavior.

The hidden section stays collapsed. Keeping the icon in place avoids both
the initial drag and a delayed return that can take focus from an editor.
An app can open its menu while the Accessibility call times out. Once
delivery starts, never retry or switch to mouse input automatically.

Some apps require a mouse click or anchor their interface to an offscreen
icon. The explicit mouse commands keep the original handoff for these apps.
Verify room before moving the selected item, check the visible target again
before clicking, and wait until the user finishes with the interface before
returning the icon. If there is no safe position, explain why the command
could not run. Showing all items remains a separate action.
