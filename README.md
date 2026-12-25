<h1 align="center">
  <img src="website/public/assets/app-icon-128.png" width="88" height="88" alt=""><br>
  TrayNook
</h1>

<p align="center">
  Keep the icons you use every day in your Mac’s menu bar.<br>
  Move the rest into a dropdown or hide them completely.
</p>

<p align="center">
  <a href="https://traynook.mahenzon.ru/">Website</a> ·
  <a href="https://github.com/TrayNook/traynook/archive/refs/heads/master.zip">Download source</a> ·
  <a href="https://github.com/TrayNook/traynook/releases/latest">Releases</a>
</p>

<p align="center">
  <img src="website/public/assets/native-ui/dropdown.png" width="400"
       alt="TrayNook’s open dropdown beneath the menu bar, with a settings gear and four app icons">
</p>

## Install

TrayNook runs on Intel and Apple silicon Macs. Until the first stable release,
use the source download above.

### Build from source

Install Xcode with Swift 6. Unzip the source archive or clone the repository,
then run these commands from the project directory.

```sh
Scripts/build-app.sh
open "dist/TrayNook Dev.app"
```

For repeat builds, follow the [development signing guide](docs/DEVELOPMENT.md#development-signing-and-permissions)
to keep your macOS permissions across rebuilds.

### Homebrew

Once the stable cask is available, install the latest universal build with
[Homebrew](https://brew.sh/).

```sh
brew install --cask traynook/tap/traynook
```

The [TrayNook tap](https://github.com/TrayNook/homebrew-tap) also supports
[installing a specific version](docs/RELEASING.md#install-or-switch-versions),
including prereleases.

Public releases are ad-hoc signed by default and distributed free through GitHub
and this custom tap. If macOS blocks opening, use **System Settings → Privacy &
Security → Open Anyway** after trying to open the app. See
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
After **Stop and Show All** or **Keep All Visible**, opening the dropdown
leaves the icons visible until you resume or apply a layout. **Show All
Temporarily** resumes the layout when you next open the dropdown.

Your layout is saved automatically. To use menu-bar glyphs instead of app icons,
grant Screen Recording in **Settings → Permissions**, reopen TrayNook and turn
on the glyph option in **General**. Your layout and preferences stay on your
Mac. TrayNook sends no analytics, application inventory, or screenshots.

TrayNook targets all stable macOS major versions receiving current Apple
security updates. Older systems may run it down to the technical minimum of
macOS 13.0, without compatibility guarantees. Release notes list the exact
environments tested. Untested versions and hardware are not certified.

## Updates

Public builds use [Sparkle](https://sparkle-project.org/) to check for stable
releases daily. On a fresh install, Sparkle downloads signed updates in the
background and can install them when you quit TrayNook. macOS may ask for
authorization or require you to grant Accessibility again.

To review updates before installation, turn off **Automatically download and
install updates** in **Settings → General → Updates**. When the tray shows a
down arrow, right-click it and choose **Update Available…** to see release notes
and installation options.

If you previously set a check or download preference in TrayNook, automatic
installation starts off. Your choice about background checks carries over.

To stop background checks, turn off **Check for updates automatically**.
You can still use **Check Now** or right-click the tray and choose **Check for
Updates…**. Checks and downloads contact GitHub over HTTPS. GitHub sees your
IP address and standard request information, including app and Sparkle versions.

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

## Documentation

[Development](docs/DEVELOPMENT.md) · [Translating](TRANSLATING.md) · [Releasing](docs/RELEASING.md) · [MIT license](LICENSE)
