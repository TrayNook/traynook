# Developing TrayNook

For a quick introduction and first launch, see the [README](../README.md).
See the [glossary](GLOSSARY.md) for layout terminology and the [architecture
decisions](adr/) for design rationale.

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
To override the development build number, set `TRAYNOOK_BUILD` to a positive integer.

### Recover permissions after changing signatures

Use these steps if TrayNook reports **Not granted** while System Settings shows
the permission enabled:

1. Quit TrayNook and reset its development permission entries:

   ```sh
   tccutil reset Accessibility io.github.mahenzon.TrayNook.dev
   tccutil reset ScreenCapture io.github.mahenzon.TrayNook.dev
   ```

2. Open `dist/TrayNook Dev.app`. In Permissions, click **Allow Accessibility…**.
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
signature, launcher, Settings, and dropdown focus without requesting permissions,
changing the layout, or saving preferences. `--diagnose` reports permission state and
aggregate inventory/capture metrics without saving images.

### Running GUI checks

Leave the keyboard and pointer idle in a logged-in GUI session. Keep each
check and its cleanup in one command. If the local development app is running,
`Scripts/with-traynook-closed.swift` quits it normally, runs the check and
verifies that the same bundle is running again, including after a failed check
or an interrupt. If it was closed, it stays closed. The wrapper refuses to quit
a public build, an active app or a development build from another checkout.

Run one check at a time. Hidden icons reappear while TrayNook is closed.
Before pausing a test session, verify that the launcher is back and the saved
icons are hidden. If the wrapper itself was force-killed, reopen the original
app with `open -g "dist/TrayNook Dev.app"` if it was running before the check.

To check a background launch, press the launcher once through Accessibility
as soon as the status item appears, before opening Settings or clicking the
menu bar. TrayNook should become frontmost and expose the dropdown buttons.
Verify both before invoking a button. Press Escape and check that focus
returns to the same control in the previous app. The packaged smoke test
also exercises the launcher before opening Settings.

AppKit can defer activation until the status item's popover is visible.
Show the popover first, then wait for its own window to become key.
If the dropdown closes or another app takes focus during that wait,
discard the request without repeating the press.

The following checks use disposable fixtures and work
without Accessibility. The menu check watches a short menu and a held menu
through WindowServer, including the transfer after 1.5 seconds. Each window
read has a 250 ms budget. A timeout alone cannot confirm dismissal.

```sh
Scripts/with-traynook-closed.swift Scripts/test-native-boundary.sh
Scripts/with-traynook-closed.swift Scripts/test-native-menu.sh --windows-only
TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel
```

CI and release verification run the AppKit suite's `ModelSmokeTests` separately
from the packaged app. To run just the recovery, activation, and editing checks,
add `--filter ModelSmokeTests` to the last command above.

The AppKit suite simulates a previous display to test stale inventory after a
switch. With two connected displays, also set `TRAYNOOK_MULTIDISPLAY_TESTS=1`
to check the switch using both screens' actual bounds.

The remaining checks require Accessibility for the invoking terminal. The
default menu check verifies registration with both normal and suppressed
notification delivery.

```sh
Scripts/with-traynook-closed.swift Scripts/test-native-menu.sh
Scripts/with-traynook-closed.swift Scripts/test-native-movement.sh
Scripts/with-traynook-closed.swift Scripts/test-native-movement.sh --clipped
Scripts/with-traynook-closed.swift Scripts/test-native-movement.sh --pointer-motion
Scripts/with-traynook-closed.swift Scripts/test-native-movement.sh --reorder
Scripts/with-traynook-closed.swift Scripts/test-native-movement.sh --relaunch-pair
Scripts/with-traynook-closed.swift Scripts/test-native-cancellation.sh
Scripts/with-traynook-closed.swift Scripts/test-native-placement.sh
```

The `--clipped` check fails if macOS does not actually clip the fixture.
For an offscreen fixture, it also attaches a menu with a Show command
and verifies that a normal click opens the menu without invoking Show.
The explicit in-place action must invoke Show once without opening the menu.
The `--reorder` check first moves one disposable source to the right and back
with the other two fixed. It then reverses and restores the pair with the
separator compact and expanded, including a cancellation while concealed.
On a crowded menu bar, append `--layout /path/to/layout.json` to `--clipped`
or `--reorder` to make room. The harness reads the layout without writing it.
It may temporarily conceal existing icons only if you saved them in Dropdown
or Always Hidden. It moves and activates only disposable test icons.
After the clipping fixture changes position, the check measures the row again
and positions its divider to protect visible neighbours. It requires one menu
action, observed dismissal, and return of the original window to its exact
frame and visibility. Both checks verify pointer return and button release.

The selective placement and cancellation checks allow only their own
source and sentinel behind the separator. They stop if the other visible
items cannot fit. Both checks verify each hidden fixture window against
every display, including displays to the left of its own row. On a crowded
display, make a window on a wider display active or run with smaller test
icons. Both sizes use the same placement and safety checks. Leave input idle.

```sh
TRAYNOOK_COMPACT_FIXTURES=1 Scripts/with-traynook-closed.swift Scripts/test-native-placement.sh
TRAYNOOK_COMPACT_FIXTURES=1 Scripts/with-traynook-closed.swift Scripts/test-native-cancellation.sh
```

Keep the original icons in their current order and compare both rows
after fixture cleanup.

The second placement cycle restarts its source behind the expanded
separator. It verifies that the new process can return to Menu Bar while
the sentinel stays hidden. To replay the inventory decisions with synthetic
windows, run `TRAYNOOK_APPKIT_TESTS=1 Scripts/with-traynook-closed.swift Scripts/test.sh --no-parallel --filter 'menuBarRelaunchBehindDivider|verifiesOffscreenReturn'`.

To check the packaged dropdown and native-menu flow using a read-only copy of
your saved layout:

```sh
Scripts/with-traynook-closed.swift Scripts/test-dropdown-ui.sh \
  --layout "$HOME/Library/Application Support/io.github.mahenzon.TrayNook.dev/layout.json" \
  --invalid-positions "dist/TrayNook Dev.app"
```

The test copies placements into an isolated identity and adds disposable
sources. **Real items assigned to Dropdown or Always Hidden can move.** The harness
checks the current inventory just before starting the copy. It stops on an
incomplete or stale scan, an unidentified source, or a third-party item
missing from the layout. Without `--layout`, use a session with only system
items and the fixtures. Avoid starting other menu-bar apps during the run.
Older packages can also reorder visible items on startup. After cleanup,
the harness compares all surviving original visible windows on each display,
including windows listed in the copy. It fails if their relative order changed
or fewer than two windows survived on a previously comparable row.
The test checks menu opening, restoration, hidden-item visibility, launcher
toggles, Settings during handoff, and cleanup. It sends Escape only to the
disposable app. The dropdown must keep focus until key release. A disposable
editor must regain focus after Escape, launcher dismissal, and native menu
dismissal. Opening Settings during a second menu must keep focus there as
the icon returns. The copied app runs with `--report-refusals` so the check
can report the stage and reason for a failed or deferred operation without
writing diagnostic history. Unit and smoke tests alone do not
verify the native interaction. See the [release checklist](RELEASING.md#native-acceptance-checks)
for what to record.

The selected icon must be visible in the safe status area, its menu must
fit onscreen, and the independent hidden icon must stay hidden. The optional
`--require-still-pointer` flag also rejects sampled pointer displacement
beyond two points. A temporary Command-drag may displace the hidden pointer.

## Local settings

Development layouts are stored at:

```text
~/Library/Application Support/io.github.mahenzon.TrayNook.dev/layout.json
```

Public builds use `io.github.mahenzon.TrayNook` instead. Unreadable or newer
layout data is preserved and disables management until **Reset Layout**.

Packaged builds keep `diagnostic-history.jsonl` beside the layout. By default
it retains up to seven days within 1 MiB. See [Local diagnostic history](DIAGNOSTICS.md)
for the fields, retention settings and troubleshooting tests. Keep raw captures
and personal diagnostic records outside version control.

To uninstall, disable Launch at Login, quit TrayNook, and delete the app.
To erase saved preferences too, remove only the app-specific Application Support
folder after quitting. Accessibility and Screen Recording approvals are managed
separately in System Settings.
