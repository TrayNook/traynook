# Developing TrayNook

For a quick introduction and first launch, see the [README](../README.md).
This guide covers local development builds, permission recovery, and checks.

## Build and run

The app has a technical minimum of macOS 13.0. Building requires Xcode with Swift 6 and a macOS version supported by that Xcode release. From the project folder:

```sh
Scripts/test.sh
Scripts/build-app.sh
open "dist/TrayNook Dev.app"
```

Development builds use the bundle identifier `io.github.mahenzon.TrayNook.dev`.
For free ad-hoc public builds and the optional notarized mode, see
[Releasing TrayNook](RELEASING.md).
Development builds, smoke tests, and `--diagnose` do not start automatic network
requests or update the production app. Update discovery and installation require
a configured public release identity and update-signing key.

## Development signing and permissions

A stable code-signing identity keeps Accessibility and Screen Recording grants
working across rebuilds. Without one, the first build uses an ad-hoc signature;
later builds refuse to replace an existing app when no development signing
identity is available.

One-time setup:

1. Open **Keychain Access → Certificate Assistant → Create a Certificate**.
   Use the name `TrayNook Dev`, identity type **Self Signed Root**, and
   certificate type **Code Signing**.
2. If the certificate landed in the System keychain, double-click it and set
   **Trust → Code Signing → Always Trust**.
3. Run `security find-identity -v -p codesigning` and confirm that
   `TrayNook Dev` is listed as valid.

The build script automatically uses a valid `TrayNook Dev` certificate. To use
another identity, set `TRAYNOOK_DEV_SIGNING_IDENTITY` when building.
To set a build number:

```sh
TRAYNOOK_BUILD=25 Scripts/build-app.sh
```

### Recover permissions after changing signatures

Use these steps if TrayNook reports **Not granted** while System Settings shows
the permission enabled:

1. Quit TrayNook and reset its development permission entries:

   ```sh
   tccutil reset Accessibility io.github.mahenzon.TrayNook.dev
   tccutil reset ScreenCapture io.github.mahenzon.TrayNook.dev
   ```

2. Open `dist/TrayNook Dev.app`. In Permissions, click **Grant Accessibility…**.
   In System Settings, click **+** and select the whole app. Toggling a stale
   entry does not update its signature.
3. If you want menu-bar icons in the dropdown, click **Grant Screen Recording…**
   and approve access. This button makes the capture attempt needed for macOS
   to list the app.
4. Quit and reopen TrayNook so macOS applies Screen Recording to the new process.

## Verification

```sh
Scripts/test.sh
Scripts/test-homebrew-cask.sh
Scripts/smoke-test.sh
"dist/TrayNook Dev.app/Contents/MacOS/TrayNook" --diagnose
```

Build the app before running the smoke test. Smoke mode checks the app bundle,
signature, launcher, and Settings without requesting permissions, changing the
layout, or saving preferences. `--diagnose` reports permission state and
aggregate inventory/capture metrics without saving images.

Quit TrayNook and leave the keyboard and pointer idle for native checks in a
logged-in GUI session. The following checks use disposable fixtures and work
without Accessibility. The menu check watches a short menu and a held menu
through WindowServer, including the transfer after 1.5 seconds. Each window
read has a 250 ms budget. A timeout alone cannot confirm dismissal.

```sh
Scripts/test-native-boundary.sh
Scripts/test-native-menu.sh --windows-only
TRAYNOOK_APPKIT_TESTS=1 Scripts/test.sh --no-parallel
```

The AppKit suite simulates a previous display to test stale inventory after a
switch. With two connected displays, also set `TRAYNOOK_MULTIDISPLAY_TESTS=1`
to check the switch using both screens' actual bounds.

The remaining checks require Accessibility for the invoking terminal. The
default menu check verifies registration with both normal and suppressed
notification delivery.

```sh
Scripts/test-native-menu.sh
Scripts/test-native-movement.sh
Scripts/test-native-movement.sh --clipped
Scripts/test-native-movement.sh --pointer-motion
Scripts/test-native-movement.sh --reorder
Scripts/test-native-movement.sh --relaunch-pair
Scripts/test-native-cancellation.sh
Scripts/test-native-placement.sh
```

The `--clipped` check fails if macOS does not actually clip the fixture.
On a crowded menu bar, append `--layout /path/to/layout.json` to `--clipped`
or `--reorder` to make room. The harness reads the layout without writing it.
It may temporarily conceal existing icons only if you saved them in Dropdown
or Always Hidden. It moves and activates only disposable test icons.

To check the packaged dropdown and native-menu flow using a read-only copy of
your saved layout:

```sh
Scripts/test-dropdown-ui.sh \
  --layout "$HOME/Library/Application Support/io.github.mahenzon.TrayNook.dev/layout.json" \
  --invalid-positions "dist/TrayNook Dev.app"
```

This check copies placements into an isolated test identity and adds disposable
sources. It checks menu opening, restoration, hidden-item visibility, launcher
toggles, Settings during handoff, and cleanup. Unit and smoke tests alone do not
verify the native interaction. See the [MVP report](MVP_REPORT.md) for acceptance
results and remaining limitations.

The dropdown check requires the pointer to return within two points and each
sampled excursion to last less than 150 ms. Add `--require-still-pointer`
before the app path to fail on any sampled displacement beyond two points.
Brief movement can fall between samples, so a passing run cannot establish
that the pointer never moved.

## Local settings

Development layouts are stored at:

```text
~/Library/Application Support/io.github.mahenzon.TrayNook.dev/layout.json
```

Public builds use `io.github.mahenzon.TrayNook` instead. Unreadable or newer
layout data is preserved and disables management until **Reset Layout**.

Packaged builds keep `diagnostic-history.jsonl` beside `layout.json`. The local
history records fixed operation/scan result codes, timestamps, retry outcomes,
affected bundle/process identifiers, and aggregate timing/count metrics. It is
also updated when the model changes from concealed to revealed, with a fixed
reason code; debounce polls and repeated revealed-state cleanup add no such event.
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

For a saved-layout deferral with `compactControlGeometry` and
`launcher.homeOffscreen`, `controlGeometryRefusal.launcherVisibleWithoutSeparator`
is the earlier observation with the separator hidden, before any launcher
reset. A missing value means there was no verified observation or the
record predates build 77. A change between observations cannot establish
why macOS hid the launcher. Only a single matching launcher window owned
by TrayNook can confirm clipping for the out-of-range slot repair.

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

Investigation receipts and operational notes stay local. `docs/evidence/`,
`docs/HANDOFF.md`, and `docs/LOG_REPAIR_PLAN.md` are ignored by Git; keep raw
captures outside the repository. Commit reusable fixes, regressions, and current
development instructions rather than machine-specific verification history.

To uninstall, disable Launch at Login, quit TrayNook, and delete the app.
To erase saved preferences too, remove only the app-specific Application Support
folder after quitting. Accessibility and Screen Recording approvals are managed
separately in System Settings.
