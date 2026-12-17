# TrayNook

Keep your Mac’s menu bar tidy. Leave frequently used icons visible, move others
to a dropdown, or hide them. Universal app for Intel and Apple silicon.

## Install

Install TrayNook with [Homebrew](https://brew.sh/) once the first stable release is in the tap.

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

1. Open TrayNook and grant **Accessibility** in Settings → Permissions.
2. In **Layout**, choose **Menu Bar**, **Dropdown**, or **Always Hidden** beside
   each app. Drag a row to reorder it or move it to another section.
3. Click the tray icon to open the dropdown. Right-click it for **Open Settings**
   or **Show All Temporarily**. Choose **Resume Layout** to hide items again.

Select an app name and use ↑ or ↓ to reorder it, or ← or → to change its
section. Turn on **Show system and offline items** to see system controls and saved apps that
aren’t running. Drag near the top or bottom of a long list to scroll.

Opening the tray shows the dropdown immediately, including while a menu is
open or a move is pending. The gear opens Settings without revealing other
items. Interrupted moves wait for idle input and a fresh inventory. After
three interruptions the queue pauses. Choose **Resume Moves** for the queue
or **Retry** beside one app. **Stop and Show All** cancels active work.

Your layout is saved automatically. Screen Recording is optional and enables
menu-bar icon previews. Your layout and preferences stay on your Mac; TrayNook
sends no analytics, application inventory, or screenshots.

TrayNook targets all stable macOS major versions receiving current Apple
security updates. Older systems may run it down to the technical minimum of
macOS 13.0, without compatibility guarantees. Release notes list the exact
environments tested; untested versions and hardware are not certified.

## Updates

Use **Check for Updates…** in Settings → General or the tray icon's context menu.
General shows the changelog. **Check automatically** is on by default and checks
at launch and daily; **Automatically download updates** is off by default.
Downloads stay in a local cache. **Install & Relaunch** approves installation
and relaunch without another Sparkle confirmation; macOS may request authorization.
Before that approval, quitting or crashing does not install a downloaded update.

Update checks and downloads contact GitHub over HTTPS, exposing the usual request
metadata and IP address. Turn off **Check automatically** to stop background
update activity; manual checks remain available. See [releasing](docs/RELEASING.md)
for update-signing setup.

## Report a problem

Open **Settings → General → Report a Problem…**, or
[create a GitHub issue](https://github.com/TrayNook/traynook/issues/new).
Diagnostics are never attached automatically. Review any copied diagnostics
before posting: they can include affected applications' bundle identifiers.

TrayNook also keeps a local diagnostic history of operation outcomes, scan
failures, timing, and affected apps' bundle/process identifiers. It retains up to
seven days within a 1 MiB limit. Item labels, window titles, images, and input
contents are excluded. This history is neither uploaded nor attached to copied
diagnostics; see [Development](docs/DEVELOPMENT.md#local-settings) for its location.

## Build from source

Requires Xcode with Swift 6.

```sh
Scripts/build-app.sh
open "dist/TrayNook Dev.app"
```

[Development](docs/DEVELOPMENT.md) · [Releasing](docs/RELEASING.md) · [MIT license](LICENSE)
