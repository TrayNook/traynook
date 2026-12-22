# Local diagnostic history

Packaged builds keep `diagnostic-history.jsonl` beside
[the saved layout](DEVELOPMENT.md#local-settings). The local history records fixed operation/scan result codes, timestamps, retry outcomes,
affected bundle/process identifiers, and aggregate timing/count metrics. It is
also updated when the model changes from concealed to revealed, with a fixed
reason code. Debounce polls and repeated revealed-state cleanup add no such event.

For an `identityReview` reveal, `bundleIdentifier` records the affected owner
when the review identifies a single valid bundle. Older events may omit it.
An ambiguous group with a saved Dropdown or Always Hidden item stops
automatic recovery because a different sibling could inherit its placement.
An unknown owner also stops recovery. A group belonging to a known app
with no hidden assignments still goes through the separator safety checks.
When checking separator placement, two consecutive scans must identify the
same misplaced source before TrayNook stops for review. Unrelated or changing
windows can trigger temporary `geometryUnavailable` recovery after three
scans. Two scans ending in unknown geometry still trigger temporary recovery.
An explicit move to Menu Bar can wait behind the divider only while its
original process, window, item and saved destination still match the request.

Run `Scripts/test.sh --filter 'ambiguousVisibleGroup|visibleSiblingChanges|rankedOwnerExit|unattributedGroup'`
to check the decision. With TrayNook quit, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter ambiguousGroupRecovery`
to replay the inventory changes, recovery and local history.

## Native window inspection

For a `nativeInspectionUnavailable` reveal, the optional `nativeInspectionRefusal`
field distinguishes a changed environment or operation state, unavailable
metadata, a missing or ambiguous window, and an owner or visibility change.
An unavailable read alone cannot establish a timeout.

For `visibilityChanged`, compare the scanner's WindowServer observation with
the later targeted read. `nativeVisibilityChange` records `becameOnscreen` or
`becameOffscreen` for the first mismatch. `bundleIdentifier` identifies that
source's owner when available and valid. This comparison requires a unique
window with the same process on both reads. While concealed, a Control Center
visibility mismatch gets one more targeted inspection after 80 ms. A changed
generation or stale inventory invalidates the result. No window IDs are stored.
A mismatch alone cannot establish what caused the change or
whether it lasted. Older records can omit these fields. To exercise the
reveal and history readback with TrayNook quit, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter BackgroundInventoryTests/visibilityChangeHistory`.

When a poll misses its deadline, goes stale or fails native inspection,
TrayNook can still keep items concealed if the full set of source windows
matches the last verified snapshot. One uniquely bound offscreen Control
Center window may shift horizontally by up to one point. Every other
window must still match, and the original snapshot remains the baseline.
On a reveal, `concealmentRefusal`
records why that fallback was unavailable. Check it separately from
`nativeInspectionRefusal`. The two checks can involve different windows.

After a targeted visibility mismatch, a full read showing only horizontal
movement gets one more full read after 80 ms within the same one-second
budget. Every owner, window, row, size and visibility bit must agree before
this retry. The final read must pass the original baseline check. The rejected
scan cannot enable edits or deliver input.

For `geometryChanged`, optional `concealmentGeometry` summarizes all differences
on the final comparison. Its `change` is `horizontal`, `otherGeometry` (including
row changes), or `identityOrVisibility` when another difference also affects
ownership, window identity or visibility. It counts changed windows and
reports whether any were onscreen, whether all belonged to previously
identified Control Center processes, and whether any horizontal shift exceeded
one point. No coordinates or window IDs are saved. Replay with TrayNook quit
using `TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter visibilityRelayout`.

- `unsafeGeometry` or `baselineUnavailable` means the previous observation
  could not support the check.
- `sourcesUnavailable` covers an absent or empty result, including a late
  read. `invalidSources` covers duplicate IDs, invalid IDs or invalid frames.
- `windowSetChanged`, `ownerChanged`, `visibilityChanged` or `geometryChanged`
  identifies the first difference in the ordered comparison. Geometry
  includes the menu-bar row. The record contains no window IDs or frames.

Earlier records and permission refusals can omit this field. Replay the
fallback with TrayNook quit using
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter 'slowDiscovery|visibilityChangeHistory'`.

For a saved-layout deferral with `compactControlGeometry` and
`launcher.homeOffscreen`, `controlGeometryRefusal.launcherVisibleWithoutSeparator`
is the earlier observation with the separator hidden, before any launcher
reset. Older records and records without a verified observation can omit this
field. A change between observations cannot establish
why macOS hid the launcher. Only a single matching launcher window owned
by TrayNook can confirm clipping for the out-of-range slot repair.

## Incomplete scans and display changes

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

If a poll expires, a previously identified Dropdown item can still request
activation. The native operation must verify fresh inventory, the selected
identity and current geometry before promotion. A refusal surfaces in Settings.
No click is queued for a later poll or repeated after delivery. To replay
both display arrangements and the click after a slow poll, run
`Scripts/test.sh --filter 'timeoutMirrors|TimeoutInventoryTests'` and
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter 'clickDuringSlowDiscovery|slowClickRevalidation|activationGates'`.

An already hidden owner can time out while another app adds or removes a
visible icon. TrayNook can retain concealment when it verifies the visible
change and the hidden windows still match. This check authorizes no input.
To replay both cases with the app quit, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter 'TimeoutInventoryTests|ConcealmentRecoveryTests'`.

A `display.changed` event during activation can mean that the active menu-bar
row moved between connected displays as focus changed. If the first scan
detects this before promotion, TrayNook discards the old geometry and prepares
once more. The new scan must verify concealment and the original source
identity before any move. A screen configuration notification still cancels
preparation. TrayNook never retries the click itself. To replay the model
with simulated delivery, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter ConcealmentRecoveryTests/activationFollowsActiveRow`.

## Returning an item after dismissal

An activation deferred by physical input retains its `activationRefusal`
stage, including when it was waiting for a previous return. A `delivery`
stage alone cannot establish whether a click reached the other app.
TrayNook never automatically repeats a click. With TrayNook quit, run
`TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel --filter deferredActivationStage`
to check the recorded outcome without posting any input.

After dismissal, automatic return waits for 500 ms without pointer movement,
dragging, scrolling or a button release. The icon can stay visible while the
user is moving the mouse. The native move still uses the system pointer.
TrayNook restores its position when each tagged event is delivered, before the
next relay poll, and leaves a newer user position alone. Run
`Scripts/test.sh --filter TargetedMenuBarEventRelayTests` to replay the timing
with simulated pointer positions. The native cancellation check above covers
real event delivery with a disposable source.

The return position needs two consecutive matches. If confirmation
disagrees, TrayNook checks again within the 500 ms wait without issuing
another move. A persistent mismatch records `returnPositionUnverified`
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
