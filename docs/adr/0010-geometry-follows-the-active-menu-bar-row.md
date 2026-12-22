---
status: accepted
---

# Geometry follows the active menu-bar row

Decided 2026-10-28 after the first native run on two displays.

## Observation

With more than one display, each `NSStatusItem` owns one `NSStatusBarWindow` per
display; `button.window` stays on the home display. The Accessibility extras
row (`AXExtrasMenuBar` item frames) is reported for the display that holds the
active application's key window and jumps whenever the user activates a window
on another display. TrayNook computed all geometry from its launcher's own
window and compared it with AX frames from whichever display was active, so a
click on the other display made every decision fail ("native window cannot be
identified safely").

## Decision

`NativeMenuBarController.noteInventory` records the display containing the
latest inventory's onscreen AX frames. `environment()` computes the safe area,
notch occlusion, display frame, and TrayNook's own launcher and separator
rects for that display; on a non-home display the rects come from TrayNook's
mirrored status windows (same width, button rect centered vertically). Every
operation still re-reads the environment before and after acting, so a display
switch mid-operation fails safely and reveals.

The environment retains these control windows' identifiers alongside their
rectangles. Single-item promotion and return use those same windows as anchors,
so validated geometry on another display cannot target the home display.

Control rectangles come from live WindowServer frames, since AppKit can retain
the compact frame after the separator expands. An expanded window belongs to
the row containing its right edge. The safe area's horizontal limits still
exclude the notch, but its vertical bounds come from the selected row's native
launcher window. The global status-bar thickness is not a per-row measurement:
a captured 24-point launcher exceeded the 22-point default and caused polling
to reveal a correctly hidden section. The auxiliary notch area can likewise
be shorter than its native status windows. Regression tests replay both cases.
An offscreen item can extend onto a neighboring desktop below its menu bar.
An exact match to the other row's height and vertical position keeps it in
the inventory without marking it visible on that desktop.

Status windows are matched to items only on the same menu-bar row, which drops
the other display's duplicates and status-level panels taller than twice the
item (DockDoor's preview). The concealing separator grows to the widest display
so hidden items leave every menu bar. If a hidden singleton still has a
visible copy on another measured row, TrayNook refreshes the expanded
separator once and marks the item for Retry until the mismatch clears.
The visible copy cannot serve as a concealment baseline.
Losing the row measurement or observing a resize does not clear a known
onscreen copy with the same window and process. An unknown row alone
cannot establish a new mirror.

If focus switches displays during a promoted item's interaction, TrayNook
can return a singleton through a previously observed copy. The same windows
must have moved together from offscreen to distinct measured rows during
promotion. A complete inventory must bind the active AX item to that copy
again before the move. The original window can disappear when its display
disconnects. On another display the return uses the current divider and
discards the original neighbor spacing for that attempt. Returning never
repeats the activation.

## Consequences

Drags happen on whichever display the user last worked on. On the user's notch
display the hidden side is under the notch, so a drag to the hidden side may
end clipped; that is accepted as success. Clipped Menu Bar items cannot be
dragged out there, but on a wider display the same items are visible and
draggable. A later option is to steer the row deliberately (a key window on
the widest display during Apply); not done.

## Clipping on one display

The compact separator can have a Menu Bar item on its left that macOS has
already clipped on the active display. Expanding it can still remove the
item from a wider display. Before expanding, TrayNook checks the native
windows from the same inventory for a visible window from that owner on
another menu-bar row. When display tops line up, another AX binding can
establish the active row. A single clipped window inside it can then account
for one matching copy on each other measured row. Extra windows and
ambiguous bindings remain protected.

On launch or Resume, TrayNook can restore clipped Menu Bar items saved
before launch or assigned by the user during this session. Apply and Retry
also include the Menu Bar items explicitly requested by that operation.
Discovery alone never authorizes an automatic move.

Each app being restored must have a single item with a unique AX binding. TrayNook checks
that all the items fit together before expanding the separator provisionally.
It then verifies each original window offscreen and inserts it at the left
edge of the visible section, working right to left to preserve relative
order. This also covers a single display with no mirrors. Every original
copy must be visible again and the hidden windows must pass verification.
A failed check reveals the section.

A possible mirror can veto concealment but cannot authorize a move. If
recovery is refused, use the display
where the item is visible, Command-drag it to the right of TrayNook and
choose **Resume Layout**. Automatic recovery never switches focus or
drags a clipped Menu Bar item.

## Status items returning while concealed

A running app can replace its status window without restarting. TrayNook
checks the new window just as it checks a relaunched app. Moving an existing
window alone does not trigger a repair. A returning hidden item can take
two ordinary polls to appear. For seven seconds TrayNook watches its exact
process and window and requires verified visibility before moving it.

WindowServer can leave a stale onscreen flag on an inactive mirror of a
returning Menu Bar item. TrayNook checks that the copy is left of a unique
matching row and clear of every display, then checks again before input.
When choosing the active display, a stale flag on the active copy can
also conflict with visible AX peers. Only a separate bound peer on a
measured row can establish the display in this case. Both AX and native
bounds of the stale copy must be left of that row and outside every
display. Aligned or ambiguous rows cannot use this exception.

If a recreated Menu Bar window is behind the divider while another copy
is still visible, TrayNook watches the exact window for up to seven seconds.
A complete scan must verify the return before dispatch. A remaining mismatch
offers Retry with the same native identity, visibility and input checks.

During a display change, discovery
keeps the previous inventory until the expanded divider can be located.
A pending repair can follow a verified mirror of the same source while
retaining its retry count. A protected timeout for a different app can
delay the move until a complete scan without exposing the hidden section.

## Separator placement

AppKit may round a requested separator position past one or more items
already grouped for hiding. If those items are immediately to its right,
TrayNook places its own divider before the next visible item or launcher.
It checks the window inventory again before the move and rescans afterward.
Moving a source back across an overshooting divider can reverse the order
of two neighbors even when the final placements look correct.
