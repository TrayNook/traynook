# Local diagnostic history

Packaged builds keep `diagnostic-history.jsonl` beside
[the saved layout](DEVELOPMENT.md#local-settings). The local history records fixed operation/scan result codes, timestamps, retry outcomes,
affected bundle/process identifiers, and aggregate timing/count metrics. It is
also updated when the model changes from concealed to revealed, with a fixed
reason code. Debounce polls and repeated revealed-state cleanup add no such event.

If all icons appear, first check whether TrayNook and its launcher are present.
An orderly quit removes the separator. Newer builds record `lifecycle` events
with the build number at launch (`started`) and normal shutdown (`completed`).
Sleep and session changes use `suspended` and `resumed`. A missing shutdown
event alone cannot establish a crash. A forced exit or slow disk can prevent
the final write.

For the AppKit replays below, follow [Running GUI checks](DEVELOPMENT.md#running-gui-checks).
The commands use `Scripts/with-traynook-closed.swift` so a running local
development app returns even if the replay fails.

For an `identityReview` reveal, `bundleIdentifier` records the affected owner
when the review identifies a single valid bundle. Older events may omit it.
An ambiguous group with a saved Dropdown or Always Hidden item stops
automatic recovery because a different sibling could inherit its placement.
An unknown owner also stops recovery. A group belonging to a known app
with no hidden assignments still goes through the separator safety checks.
When checking separator placement, two consecutive scans must identify the
same misplaced source before TrayNook stops for review. Unrelated or changing
windows can trigger temporary `geometryUnavailable` recovery after three
scans. Two scans ending in unknown geometry trigger temporary recovery.
If the entire row loses its boundary, scans within the first 500 ms count
as one observation. A valid row clears that wait.

After a menu closes, a visible neighbour can still report its old position
while the separator has already moved back. TrayNook waits 200 ms and
scans the row again if the two overlap, if the whole row loses its
separator or if a window disappears between the scan and inspection.
Only one replacement scan is allowed. A confirmed misplaced item or an
identity change that requires a reveal still takes priority. Run
`Scripts/test.sh --filter returningMenuNeighbour` to replay the positions.
The serial AppKit test `missingWindowDuringReturn` also covers cancellation,
permission loss and a window that stays missing.

An explicit move to Menu Bar can wait behind the divider only while its
original process, window, item and saved destination still match the request.

Run `Scripts/test.sh --filter 'ambiguousVisibleGroup|visibleSiblingChanges|rankedOwnerExit|unattributedGroup'`
to check the decision. Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter ambiguousGroupRecovery`
to replay the inventory changes, recovery and local history.

## Saved layout recovery

Copy Diagnostics includes `Saved layout state`. The app tracks the current
intent separately from the result of a native operation. A new attempt gets
a new identifier. A late reply cannot replace a newer decision. A fresh
Resume preserves the order of visible items. It never repeats a click,
a promotion or an explicit reorder.

- `waiting` gives the reason for a retry. `reapplyNotBefore` gives the earliest
  retry time. Recovery waits for a usable inventory, a closed dropdown and
  idle input. Sleep suspends pending work until the session is active.
- `waiting (unsafeConcealment)` with no deadline means that the final check
  found an obstacle. Two fresh, complete scans on the same display must agree
  that the obstacle cleared. The owner may disappear, or the original window
  may regain its unique binding to a saved hidden app. When a temporary
  system item disappears, previously verified controls can remain visible.
  TrayNook checks their window IDs, process, positions and Accessibility
  identifiers. A copy on a different display cannot replace the original
  control. One unrelated, fully measured visible icon can shift horizontally
  by one point relative to the first reading.
  The next operation checks the active display and the obstacle again before
  moving items. The final check still covers the divider and the whole row.
- `checkingVisibility` follows an expansion or display change. A later
  complete observation can reach `verifiedVisibility` when the controls
  and measurable hidden owners agree with the window baseline and no
  outstanding move or visible copy remains. An absent app has no window to
  verify. The status cannot certify what happened between observations.
- `review` requires explicit action. Check the message in Settings. Stop
  and Show All and Keep All Visible leave automatic recovery paused.
  Show All Temporarily resumes when the dropdown opens again.

During automatic recovery a hidden app can first report a new status window
offscreen. TrayNook remembers a single verified window for up to seven seconds
across the initial poll and the operation scan. If it becomes visibly misplaced
during that interval, TrayNook can return that item while leaving the other
icons hidden. A change to the Accessibility identifier on the same window
does not count as a relaunch. A display change before the drag starts
preserves the retry budget and cooldown.

Run `Scripts/test.sh --filter 'LayoutRecoveryTests|AppModelInventoryTests'`
for the recovery and window identity checks.
Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'recoveryIntent|horizontalRecovery|interruptedExplicitResume|resumeOnOpenAfterUnavailablePoll'`
for the model and native controls.

## Native window inspection

When an app starts or exits during a layout scan, TrayNook checks whether
the change involves the saved layout, the previous inventory or the new
sample. An unknown owner also invalidates the sample. TrayNook can replace
the read once within its original three-second deadline. A second change
defers automatic recovery until a fresh poll. No movement or click is
replayed by this check. Losing Accessibility access stops the operation
even if a pending scan still reports permission. An incomplete poll cannot
reinstate access by itself.

Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'supersededLayoutScan|revokedDuringLayoutScan'`
to verify these cases.

A poll that detects a restarted hidden app uses the proposed process only
to calculate that sample's geometry. The native controller keeps the last
accepted binding until the model publishes the new inventory. A discarded
poll cannot change which process owns a hidden item. Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter stagesHiddenProcessUntilAcceptance`
to verify that a discarded scan preserves the binding.

A failed layout scan can remove the compact separator. When TrayNook shows
it again, it reattaches its saved position so macOS also restores the copy
on the other display. A detached copy can grow in the wrong direction and
leave every icon on that display visible. The boundary check in
[Development](DEVELOPMENT.md) verifies each display across three cycles.

When a hidden icon has a visible copy on another display, TrayNook requests
one divider adjustment. If the same app replaces that window, relaunches or
gains another visible copy, TrayNook waits for two consecutive observations
of the same new process and window before adjusting again. This avoids
repeated adjustments while windows change on every poll.

An open panel for another icon can block the adjustment. The next eligible
inspection retries it while the mismatch persists. Show All or a resolved
mismatch clears the request. Retry in Settings requests an immediate adjustment.
The native log records the adjustment only when the divider length changes.
A later observation must confirm that the copy disappeared. Run
`Scripts/test.sh --filter 'delayedMirrorRefresh|replacedMirrorRefresh'`
to check the retry behavior.

For a `nativeInspectionUnavailable` reveal, the optional `nativeInspectionRefusal`
field distinguishes a changed environment or operation state, unavailable
metadata, a missing or ambiguous window, and an owner or visibility change.
An unavailable read alone cannot establish a timeout.

For `visibilityChanged`, compare the scanner's WindowServer observation with
the later targeted read. `nativeVisibilityChange` records `becameOnscreen` or
`becameOffscreen` for the first mismatch. `bundleIdentifier` identifies that
source's owner when available and valid. This comparison requires a unique
window with the same process on both reads. While concealed, a Control Center
visibility mismatch gets one more targeted inspection after 80 ms.
If the mismatch persists, background polling can spend up to 500 ms on
one new Accessibility scan. The same check applies when the indicator
shifts TrayNook's controls during inspection. In that case the first
refusal can be `environmentChanged` before the visibility comparison runs.
The new scan must be complete, preserve window
identities, owners, heights, widths and vertical positions, and limit
visibility changes to Control Center. It must pass its own native inspection.
A user reveal or a newer operation invalidates the pending result. No
window IDs are stored.
A mismatch alone cannot establish what caused the change or
whether it lasted. Older records can omit these fields. To exercise the
reveal and history readback, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter BackgroundInventoryTests/visibilityChangeHistory`.

While Settings has keyboard focus on Layout, one hidden app timing out
can temporarily disable editing. If the last complete row is unchanged
and the app has a single verified window, TrayNook waits 80 ms and
requests one fresh scan with a 500 ms limit. Only a complete scan of the
same owner and row followed by native inspection can restore editing.
A repeated failure waits for normal polling. This check does not run in
the background or replay an edit. Run the serial AppKit suite with
`--filter editingTimeout` to exercise this case.

When a poll misses its deadline, goes stale or fails native inspection,
TrayNook can still keep items concealed if the full set of source windows
matches the last verified snapshot. One uniquely bound offscreen Control
Center window may shift horizontally by up to one point. Every other
window must still match, and the original snapshot remains the baseline.
On a reveal, `concealmentRefusal`
records why that fallback was unavailable. Check it separately from
`nativeInspectionRefusal`. The two checks can involve different windows.

After a missed deadline, stale scan or failed inspection, a full read showing
only horizontal movement gets one more full read after 80 ms within the same
one-second budget. Every owner, window, row, size and visibility bit must agree before
this retry. If discovery missed its deadline and the full window list is
unavailable, TrayNook can use the same single retry while time remains.
The final read must pass the original baseline check. The rejected scan
cannot enable edits or deliver input.

For `geometryChanged`, optional `concealmentGeometry` summarizes all differences
on the final comparison. Its `change` is `horizontal`, `otherGeometry` (including
row changes), or `identityOrVisibility` when another difference also affects
ownership, window identity or visibility. It counts changed windows and
reports whether any were onscreen, whether all belonged to previously
identified Control Center processes, and whether any horizontal shift exceeded
one point. No coordinates or window IDs are saved. Replay
using `TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter visibilityRelayout`.

- `unsafeGeometry` or `baselineUnavailable` means the previous observation
  could not support the check.
- `sourcesUnavailable` covers an absent or empty result, including a late
  read. `invalidSources` covers duplicate IDs, invalid IDs or invalid frames.
- `windowSetChanged`, `ownerChanged`, `visibilityChanged` or `geometryChanged`
  identifies the first difference in the ordered comparison. Geometry
  includes the menu-bar row. The record contains no window IDs or frames.

Earlier records and permission refusals can omit this field. Replay the
fallback using
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'slowDiscovery|visibilityChangeHistory'`.

For a saved-layout deferral with `compactControlGeometry` and
`launcher.homeOffscreen`, `controlGeometryRefusal.launcherVisibleWithoutSeparator`
is the earlier observation with the separator hidden, before any launcher
reset. Older records and records without a verified observation can omit this
field. A change between observations cannot establish
why macOS hid the launcher. Only a single matching launcher window owned
by TrayNook can confirm clipping for the out-of-range slot repair.

After both launcher checks report it offscreen, `waiting (launcherOffscreen)`
keeps the normal inventory poll running. Once the retry deadline passes,
each poll can hold off a full layout attempt while the same home row still
reports a uniquely owned, offscreen launcher with no slot repair due.
A usable launcher, a switch to another row or a slot beyond the widest
display allows another attempt with the usual input and inventory checks.
Only native preparation can reset the launcher. Apply Saved Layout remains
available. Replay these cases with
`Scripts/test.sh --filter 'clippedLauncherRetry|launcherObstruction|launcherResetRequiresExactWindow'`.

## Incomplete scans and display changes

If a display change interrupts the return of clipped Menu Bar items,
a complete scan can skip a closed app so the other icons can return.
TrayNook remembers which icons belonged to its left. Reorder, Undo and
Redo update that slot while the app is closed. If the item reappears
behind the divider, TrayNook checks its window and the visible row before
moving it. A neighbour crossing the launcher or entering the gap makes
TrayNook wait for a fresh destination. Run
`Scripts/test.sh --filter 'lateClippedAnchor|recheckReturnDestination'`
to check the destination.

If a skipped icon reappears with a visible copy on another measured
display, TrayNook waits up to seven seconds for the copy to disappear.
The icon stays available for Retry if the wait expires. Undo of Forget
or a placement change restores the offline icon’s position relative to
other skipped icons until the next reveal. Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter pairedClippedReturn`
to check the wait, Undo and the safety reveal for an unverified row.

While a Command-drag is in progress, lifting one icon can shift its
neighbours. For visible reordering, TrayNook holds the hidden, idle
pointer in the source slot so a clipped neighbour does not slide into
view. A visibility change still invalidates the drop. TrayNook reads
the drop edge again after the hold and checks
the row when the event is posted. A changed owner, order or display
invalidates the destination. If the original fallback is also stale,
cleanup addresses the release to the pressed source. A missing relay
acknowledgment alone cannot establish that the button is still down.
Run `Scripts/test.sh --filter 'crowdedReorderHold|dragAnchorDuringHold|interruptedDragRelease'`
to check the row and release decisions without sending input. To verify that
the expanded separator can still be found by window ID while offscreen, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter offscreenDragAnchor`.

During a rightward reorder, the last icon the source passed can still be
sliding left after the destination settles. TrayNook checks those three
windows for overlap for up to 250 ms within the 500 ms verification budget.
The full inventory still has to confirm the new order.

Before or after a placement or reorder, a single Accessibility message
timeout from an unrelated owner with one window can trigger one fresh read
after 80 ms. The original deadline still applies. The replacement must be
complete, with the same windows, positions and visibility. A changed row,
lost permission or active input stops the recheck. No drag or click is
repeated. Run `Scripts/test.sh --filter 'rightwardReorderAnimation|movementTimeout'`.

Undo and Redo can save an order during another app's protected timeout.
The native reorder waits for a complete scan of the same visible windows.
It skips the timed-out owner. A reveal or display change cancels the
pending reorder. Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'skippedClippedReturn|undoDuringTimeout'`
to check the interruption, relaunch and order edits.

WindowServer reports the status windows before Accessibility reports the
icons. A row can move between those two reads even when every app answers.
Before expanding the separator, TrayNook checks the window list again.
A change defers recovery with `inventoryUnavailable` at `finalConcealment`.

During separator preparation, a single Accessibility message timeout
can get one new scan after 80 ms within the original three-second deadline.
`initialNativeInventory` and all `repositionedNativeInventory` reads share
one replacement. It must be complete, with unchanged native windows and a
single verified item for the same process and bundle. After repositioning,
the separator and launcher must also stay in place. A second timeout, a
changed row or interrupted input stops the attempt.
Run `Scripts/test.sh --filter initialLayoutTimeout` to check this path.

If `repositionedNativeInventory`, `operationInventory` before placement
or the final scan before expansion reports only `ownerUnavailable` failures, TrayNook can
wait 80 ms and read the complete inventory once more within the original
three-second deadline. The new scan must identify the same native windows
and processes with unchanged geometry and visibility. The usual permission,
input and final window checks still apply. The first deferred inventory and
the second read belong to the same layout attempt. No placement or click is
repeated. The initial operation scan shares its replacement with workspace
changes. Reads after moving an external item do not get an owner retry. Run
`Scripts/test.sh --filter finalConcealmentOwnerGap` and include
`placementOwnerGap` in the serial AppKit checks to exercise both stages.

The same deferral applies when a saved hidden icon loses its window
binding and the exact window from the preceding placement scan now appears
as a separate, unverified obstacle. This requires a single matching icon
from the same process. A separate confirmed obstacle still stops recovery
with `unsafeConcealment`. A deferral leaves the icons visible until a
fresh scan and idle input allow another attempt.

Check the decision with `Scripts/test.sh --filter finalConcealment`. Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'recoveryAfterRowShift|unknownGeometryRecovers'`
to check the timing and automatic retry.

An incomplete Accessibility inventory can still support saved-layout recovery.
For a `scanIncomplete` sample, `protectedTimeouts: true` means every failing
owner timed out and had one visible, uniquely bound, protected item on the
active row. Additional windows must be visible, equal-width copies on distinct
menu bars measured from TrayNook's controls. The displays may have different
row heights. Native operations recheck the full window list, including mirrors,
after the scan. TrayNook
keeps those owners visible, skips optional reordering and leaves the saved
layout untouched. Other verified items can be concealed and opened. When
an owner responds again, TrayNook can retry just its saved hidden placement.
Missing or ambiguous windows, expired scans, permission loss and exhausted
scan budgets do not qualify. Check the saved-layout outcome separately.

For a dropdown click, `protectedTimeouts: false` can still precede a successful
`activation`. A hidden app that stops answering Accessibility has no visible
placeholder. TrayNook checks that it already concealed that process, that each
copy remains offscreen on a distinct row and that the active copy is behind
the separator. The windows must match before and after the scan, including
any stale visibility flags. A measured visible row or an unknown owner
prevents this exception. These checks
can also refresh the dropdown after a display switch.

At startup, a timed-out app may have a clipped icon on one display and a
visible copy on another. While layout recovery waits, the dropdown can open
a responsive icon already visible on the active row without moving it.
Neither path enables editing or applying the layout. The selected app must
answer and pass the usual identity, visibility and delivery checks. Run
`Scripts/test.sh --filter TimeoutInventoryTests` and include
`dropdownDuringHiddenTimeout` and `dropdownDuringStartupTimeout` in the
serial AppKit checks.

A normal dropdown click makes the selected icon visible beside the launcher
before asking the icon to open its own menu or panel. The same handoff
applies to **Open Secondary Menu**. The app verifies the new position and
original window ID, then returns the icon after dismissal.

Only **Open Without Showing Icon** can invoke the first entry of a hidden
icon’s attached menu. That command must be enabled, support a press,
have no submenu and be titled exactly `Show <app name>` or `Open <app name>`.
TrayNook rechecks the command before acting. This avoids opening a menu
outside the display. If the app doesn’t implement the optional menu attributes,
TrayNook uses the icon’s advertised action. A timeout still stops the attempt.

WindowServer can report a hidden icon as onscreen even when it is entirely
outside every display. TrayNook checks that it concealed the selected icon
for the same process, that both its Accessibility frame and native window
are behind the divider and left of the active display, and that neither
touches any display. TrayNook preserves the raw visibility flag for
identity checks. It compares the app’s windows again after reading the menu.

For apps with several icons, each Accessibility item must match a distinct
native window in its own process. This includes apps with helper processes.
A visible sibling can stay on the menu bar. A second display
with a visible sibling must repeat the whole row, including the hidden slot.
A visible copy of the selected icon or an ambiguous match blocks the action.
TrayNook ignores a floating panel only when the scan excluded it from menu
bar candidates and the panel stayed put. A temporary move also requires
a fresh row check, a safe landing position and a verified return slot.

After reconnecting a display, macOS can keep two hidden windows at one
position with different menu bar heights. A dropdown action can use the
one whose center matches the Accessibility item and whose height matches
the measured row. Both windows must stay offscreen and unchanged until
the first drag event or the in-place action. The handoff must verify that the
same window landed onscreen before pressing it. This binding never assigns
sibling ranks, changes saved placements or authorizes a mouse click.

When macOS exchanges two windows of a single hidden icon between displays,
an Accessibility action can follow the same icon at the same position. Both scans
must identify the same process and the same two windows in exactly exchanged
positions outside all displays. Extra copies must stay in their original
slots on separate displays. On side-by-side displays, the two slots must
match in width and distance from their respective right edges. A replacement
window, a new sibling or a timeout for the selected app stops this handoff.
Mouse commands cannot use it.

The native log distinguishes a changed dropdown selection, a window change
during scanning and an unverified placement. Check these messages alongside
`activationRefusal: preparation` when all inventory scans completed.
Run `Scripts/test.sh --filter 'staleOnscreenAction|staleSiblingAction|reconnectedHiddenIcon|optionalActionAttributes|visibleAndClippedActions|hiddenProxyAcrossDisplays|hiddenWindowExchange|cachedProxySelection|hiddenDropdownTimeout|hiddenTimeoutBindings'`
to replay these checks with one to three displays.

A normal dropdown click asks the visible icon for `AXPress`, or
`AXShowMenu` if that is the only supported menu action. **Open Secondary
Menu** requires `AXShowMenu`. TrayNook checks the same window, owner, frame,
visibility and Accessibility element again just before dispatch. There is no automatic mouse fallback, even if a menu
holds the Accessibility call past its timeout. Run
`Scripts/test.sh --filter 'nativeMenuHandoff|openOwnerCommand|directActionSelection|hiddenActionBinding|recheckActionAfterWindowRead'`
to check routing and identity changes.

If a poll expires, a previously identified Dropdown item can still request
activation. The native operation must verify fresh inventory, the selected
identity and current geometry before acting. If a read fails with
`inventoryUnavailable`, TrayNook can restart preparation twice, 80 ms apart,
within the same three-second scan budget. A rejected selection, cancellation,
or posted drag stops these retries. A change of active row is handled separately.

After a drag, a missing bundle identifier on an unchanged window and process
can delay verification within the 500 ms landing check. A new read must match
all original bindings before the click. No drag or click is replayed.
A failed activation leaves Settings closed. An interruption before delivery
shows “Couldn’t open the menu. Try again.” in the next dropdown. Once a press
may have reached the app, check the app before trying again. A verified
automatic return clears the interruption notice for that promotion only.
Losing the original window does not verify its return. The activation stage
and reason remain in diagnostic history.

Run `Scripts/test.sh --filter HandoffRecoveryTests` to check the interruption
messages, retry limits, landing checks and delivery boundary. To replay
both display arrangements and the click after a slow poll, run
`Scripts/test.sh --filter 'timeoutMirrors|TimeoutInventoryTests'` and
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'clickDuringSlowDiscovery|slowClickRevalidation|activationGates'`.

For **Open with Mouse** and **Open Secondary Menu with Mouse**, moving the pointer can
change the item under it. Before pressing either button, TrayNook repeats
the Accessibility hit test and checks the selected window alongside the
launcher and separator. A missing, moved, hidden or replaced window stops
the press. Even if the window stays in place, the hit must still have
the selected item's Accessibility identifier. A timeout or malformed
identifier cannot stand in for an item without an identifier. Run
`Scripts/test.sh --filter 'recheckAfterHover|staleHitAfterHover|missingHitIdentifier'`
to check the event sequence and window comparison without posting input.

An app can replace an icon inside the same window while TrayNook reads
the list of windows or available actions. The pointer hit test follows
the full window read. For a native Accessibility action, TrayNook looks
up the item again after both reads and checks the element, frame and
identifier. If the check fails before dispatch, a promoted icon can
return without waiting for a menu. A timeout after dispatch still
requires evidence of dismissal or an explicit return. Run
`Scripts/test.sh --filter 'recheckActionAfterWindowRead|uncertainDeliveryIsNotCleanedUp'`
to check that distinction.

An already hidden owner can time out while another app adds or removes a
visible icon. TrayNook can retain concealment when it verifies the visible
change and the hidden windows still match. This check authorizes no input.
To replay both cases, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'TimeoutInventoryTests|ConcealmentRecoveryTests'`.

A `display.changed` event during activation can mean that the active menu-bar
row moved between connected displays as focus changed. If the first scan
detects this before promotion, TrayNook discards the old geometry and prepares
once more. The new scan must verify concealment and the original source
identity before any move. A screen configuration notification still cancels
preparation. TrayNook never retries the click itself. To replay the model
with simulated delivery, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter ConcealmentRecoveryTests/activationFollowsActiveRow`.

## Returning an item after dismissal

An activation deferred by physical input retains its `activationRefusal`
stage, including when it was waiting for a previous return. A `delivery`
stage alone cannot establish whether a click reached the other app.
TrayNook never automatically repeats a click. Run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter deferredActivationStage`
to check the recorded outcome without posting any input.

After a temporary move, closing a popup can leave an editor in front. While the selected app is
frontmost and has a visible window or panel, TrayNook waits to return its
icon. This includes windows that were open before activation. Closing the
window or switching apps lets the return continue. TrayNook checks again
before posting the mouse-down event, including on retries. It reads window
metadata and input timing without reading text or recording keys.

Automatic return also waits for one second after keyboard presses and
releases, and for 500 ms after pointer movement, dragging, scrolling or a
button release. Run `Scripts/test.sh --filter 'editorKeepsFocus|returnFocus|replacedWhileCheckingFocus|quietAfterTyping'`
to check the handoff. The native move still uses the system pointer.
TrayNook restores its position when each tagged event is delivered, before the
next relay poll, and leaves a newer user position alone. For an offscreen
drag below a wider display, macOS can clamp the pointer to the nearest
screen or to the left edge of the active menu bar. TrayNook accepts the
second position only if that row belongs to a single display and input
is still idle. The event destination stays bound to the original window. Run
`Scripts/test.sh --filter TargetedMenuBarEventRelayTests` to replay the timing
with simulated pointer positions. The native cancellation check above covers
real event delivery with a disposable source.

The return position needs two consecutive matches. If confirmation
disagrees, TrayNook checks again within the 500 ms wait without issuing
another move. An interrupted drag can still land while the next attempt
waits for idle input or Accessibility. TrayNook checks the slot again
using the same windows it will validate before pressing.

If a display change cancels the event relay while the same return is
pending, the dismissal watcher can retry the return after revalidation.
Cancelling the task or choosing Show All stops the retry. Run
`Scripts/test.sh --filter 'interruptedReturnRelay|cancelledReturnRelay'`
to check those decisions without sending input.

Repeated `inventoryUnavailable` results at `selectedReturnRefusal: targetedMove`
can occur when lifting the icon shifts its neighbours past inactive windows.
TrayNook holds the hidden, idle pointer in the icon's verified slot until
release. If the icon is clipped and the pointer is at the left edge, it
moves the pointer clear of the bar to keep the divider on the row.
It restores the original position only if the pointer stayed there and
input is still idle. A missing divider or changed order still prevents a
drop. Run `Scripts/test.sh --filter 'visibleReturnHold|returnAtDisplayEdge'`
for the placement and interruption checks.

If an activation stops at `previousReturn`, the chosen app has not received
the click. Check the preceding `selectedReturn` for the previous app. A new
dropdown selection can proceed without another drag when the original icon
is already offscreen behind the expanded separator. Two matching native
reads must bracket a fresh Accessibility check of that window. A visible
copy or an ambiguous binding rules out this fallback. If the selection
itself starts a return, TrayNook first gives the exact position the full
500 ms to settle. The fallback can leave a different order within the
hidden section. It never rewrites the saved layout or repeats the click.

A persistent mismatch during automatic return records `returnPositionUnverified`
at `selectedReturnRefusal: returnPosition`. Older records can say
`unknown` at that stage. Group attempts by the selected return's
`operationID` and check for a later completion. A parent activation
can report the same failure under its own ID. Replay the checks with
`Scripts/test.sh --filter 'HandoffRecoveryTests|NativeGeometryTests|DiagnosticHistoryTests'`.

## Retention and storage

The default history expires entries after seven days. The 1 MiB cap can evict
older entries sooner. Writes run on a serial utility queue, and the file is
private to the current user. Malformed, newer-schema, oversized, or inaccessible
existing histories are preserved and recording stops with a fixed log message.
Saved layout management continues independently of history storage failure.

For longer local investigations, the development app alone supports the
machine-local preference `ExtendedLocalDiagnosticHistory`. When enabled in
`io.github.mahenzon.TrayNook.dev`, it retains up to 30 days within 32 MiB after
relaunch. Public builds ignore that preference and retain the seven-day/1 MiB
defaults. This changes only the local file's limits; no upload is added.

For histories of at least 64 KiB on a volume that supports file cloning,
TrayNook can expire a contiguous prefix without rewriting all surviving rows.
It replaces the expired bytes with spaces after the schema object in a private
copy-on-write clone, appends the event, then atomically replaces the file.
Parse the first line as JSON. Its trailing whitespace counts toward the byte
limit and the entire line stays within 64 KiB on this path. Full compaction
reclaims that space before evicting live rows. It also handles noncontiguous
expiry after a clock adjustment, long expired prefixes and unavailable clones.
Run `Scripts/test.sh --filter DiagnosticHistoryTests` to check rotation and
reopening with disposable histories.

The history contains no item labels, window titles, captured pixels, pointer/key
contents, or complete application inventory. Copy Diagnostics still copies only
the current state report. Smoke tests, `--diagnose`, unit tests, and disposable
native harnesses do not write the user's diagnostic history.
