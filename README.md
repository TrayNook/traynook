# TrayNook

Keep your Mac’s menu bar tidy. Leave frequently used icons visible, move others
to a dropdown, or hide them. Universal app for Intel and Apple silicon.

## Install

If the [Homebrew](https://brew.sh/) tap has no stable release yet,
[build from source](#build-from-source). To install the latest stable version, run

```sh
brew install --cask traynook/tap/traynook
```

The [TrayNook tap](https://github.com/TrayNook/homebrew-tap) keeps a cask
for each version, including prereleases. See [switching versions](docs/RELEASING.md#install-or-switch-versions).

Public releases are ad-hoc signed by default and distributed free through GitHub
and this custom tap. If macOS blocks opening, use **System Settings → Privacy &
Security → Open Anyway** after trying to open the app; see
[Apple's instructions](https://support.apple.com/en-us/102445). Ad-hoc updates may
require Accessibility approval again. Optional notarized builds are identified
in release notes.

## Use

1. Open TrayNook, choose **Allow Accessibility…**, then enable TrayNook in
   **System Settings → Privacy & Security → Accessibility**.
2. In **Layout**, choose **Menu Bar**, **Dropdown**, or **Always Hidden** beside
   each app. Drag a row to reorder it or move it to another section.
3. Click the tray icon to open the dropdown. Right-click it for **Open Settings**
   or **Show All Temporarily**. Choose **Resume Layout** to hide items again.

Select an app name and use ↑ or ↓ to reorder it, or ← or → to change its
section. Turn on **Show system and offline items** to see system controls and saved apps that
aren’t running. Drag near the top or bottom of a long list to scroll.

On launch, after a display change, and when you choose **Resume Layout**,
TrayNook hides the assigned items and leaves the visible icons in their current
order. To restore their saved order, choose **Apply Saved Layout** from the
Layout menu. If the separator cannot fit safely, the items stay revealed.

Opening the tray shows the dropdown immediately, including while a menu is
open or a move is pending. The gear opens Settings without revealing other
items. Interrupted moves wait for idle input and a fresh inventory. After
three interruptions the queue pauses. Choose **Resume Moves** for the queue
or **Retry** beside one app. **Stop and Show All** cancels active work.

Your layout is saved automatically. To use menu-bar glyphs instead of app icons,
grant Screen Recording in **Settings → Permissions**, reopen TrayNook and turn
on the glyph option in **General**. Your layout and preferences stay on your
Mac. TrayNook sends no analytics, application inventory, or screenshots.

TrayNook targets all stable macOS major versions receiving current Apple
security updates. Older systems may run it down to the technical minimum of
macOS 13.0, without compatibility guarantees. Release notes list the exact
environments tested; untested versions and hardware are not certified.

## Updates

In a public build, choose **Settings → General → Updates → Check Now** or
right-click the tray icon and choose **Check for Updates…**. When an update
is available, expand **Release notes** in General to see what's changed.

**Check for updates automatically** is on by default and checks at launch and
daily. **Automatically download updates** is off by default. Downloads stay in
a local cache until you choose **Install & Relaunch**. Quitting or crashing
before approval leaves the app unchanged. macOS may ask for authorization.

Update checks and downloads contact GitHub over HTTPS, exposing the usual request
metadata and IP address. Turn off **Check for updates automatically** to stop
background checks. You can still check manually.

## Report a problem

Open **Settings → General → Diagnostics → Report a Problem…**, or
[create a GitHub issue](https://github.com/TrayNook/traynook/issues/new).
Diagnostics are never attached automatically. Review any copied diagnostics
before posting. They can include affected applications' bundle identifiers.

TrayNook also keeps a local diagnostic history of operation outcomes, scan
failures, timing, and affected apps' bundle/process identifiers. It retains up to
seven days within a 1 MiB limit. Item labels, window titles, images, and input
contents are excluded. This [local history](docs/DEVELOPMENT.md#local-settings)
stays on your Mac and is excluded from copied diagnostics.

## Build from source

Requires Xcode with Swift 6.

```sh
Scripts/build-app.sh
open "dist/TrayNook Dev.app"
```

[Development](docs/DEVELOPMENT.md) · [Translating](TRANSLATING.md) · [Releasing](docs/RELEASING.md) · [MIT license](LICENSE)
