# Using TrayNook

[Install TrayNook](../README.md#install) · [Updates](#updates) · [Report a problem](#report-a-problem)

Click the tray in your menu bar to open the dropdown. Click an app to
show its real icon beside TrayNook and open the icon’s usual menu or panel.
Other hidden icons stay hidden. TrayNook returns the icon after you dismiss
the menu or finish using the panel. When you dismiss a menu, you can
continue typing in the app you were using. If you open a window or switch
apps, returning the icon leaves keyboard focus where you put it.

Right-click an app in the dropdown for additional options.

- **Open Without Showing Icon** leaves the icon hidden. If its menu starts
  with **Show** or **Open** followed by the app’s exact name, this option
  opens the app window directly. Other apps may open a menu offscreen.
- **Open Secondary Menu** requests the app’s alternate menu when available.
- **Open with Mouse** and **Open Secondary Menu with Mouse** send a left or
  right click to the visible icon for apps that need a physical click.

<p align="center">
  <img src="../website/public/assets/native-ui/dropdown.png" width="400"
       alt="TrayNook’s dropdown with the settings gear on the left and four app icons beside it">
</p>

## Arrange your icons

Click the gear or right-click the tray and choose **Open Settings**.
In [**Layout**](../website/public/assets/native-ui/layout.png), choose a
destination beside each app. The app keeps running in all three places.

- **Menu Bar** keeps the icon in sight.
- **Dropdown** puts it inside the tray.
- **Always Hidden** hides it from both the menu bar and the dropdown.

Drag a row to move or reorder it. Hold it near the top or bottom of a long
list to scroll. With an app name selected, use ↑ or ↓ to reorder it and
← or → to change sections. TrayNook saves your changes automatically.

### How do I bring an icon back?

Right-click the tray and choose **Show All Temporarily**. Open the dropdown
again or choose **Resume Layout** to hide the icons again. To keep an icon
visible, choose **Menu Bar** beside it in **Layout**.

If an app is missing from the list, turn on **Show system and offline items**
to see system controls and saved apps that aren’t running.

### Why do the icons look different in the dropdown?

TrayNook uses app icons by default. To see the symbols from your menu bar,
grant **Screen Recording** in **Settings → Permissions**. Quit and reopen
TrayNook, then turn on **Show menu-bar glyphs instead of app icons in the
dropdown** in **General**. Captured images stay in memory for that session.

## Troubleshooting

### Why are some icons still visible?

TrayNook leaves protected system controls and icons it can’t reliably identify
in place. If there isn’t enough room for the separator, TrayNook leaves
items visible. Free up some space, then choose **Apply Saved Layout** from
the **…** menu in **Layout**.

### How do I restore the order I saved?

When TrayNook starts, your display setup changes, or you choose **Resume Layout**,
TrayNook hides the assigned icons and keeps visible icons in their current
order. Choose **Layout → … → Apply Saved Layout** to restore their saved order.

### What if a move pauses?

TrayNook waits until you stop typing or moving the pointer, then checks the
menu bar again. After three interruptions, it pauses pending moves. Choose
**Resume Moves** to continue or **Retry** beside an individual app when available.

**Stop and Show All** cancels active moves. After **Stop and Show All** or
**Keep All Visible**, icons stay visible even when you open the dropdown.
You can still edit placements and use Undo or Redo while icons stay visible.
Choose **Resume Layout** or **Apply Saved Layout** to hide them again.

### What if macOS can’t verify TrayNook?

Public builds use ad-hoc signing by default. The [release notes](https://github.com/TrayNook/traynook/releases)
identify notarized builds. Review [Apple’s guidance for your specific alert](https://support.apple.com/en-us/102445)
before deciding whether to open the app.

TrayNook targets stable macOS versions receiving Apple security updates.
Older versions down to macOS 13 may work, but compatibility can vary.

## Updates

Public builds use [Sparkle](https://sparkle-project.org/) to check for stable
releases daily. On a fresh install, TrayNook downloads signed updates in the
background and can install them when you quit. After an update, macOS may
ask you to grant Accessibility again.

In **Settings → General → Updates**, you can choose how updates work.

- To review releases first, turn off **Automatically download and install updates**.
  When a down arrow appears on the tray, right-click it and choose **Update Available…**.
- To stop background checks, turn off **Check for updates automatically**.
  You can still use **Check Now** or right-click the tray and choose **Check for Updates…**.

If you previously set a check or download preference, automatic installation
starts off. TrayNook keeps your preference for background checks.
Checks and downloads contact GitHub over HTTPS. GitHub sees your IP address
and request information, including the app and Sparkle versions.

The [TrayNook tap](https://github.com/TrayNook/homebrew-tap) also lets you
[install a specific version](RELEASING.md#install-or-switch-versions), including prereleases.

## Report a problem

Open **Settings → General → Diagnostics → Report a Problem…** or
[create a GitHub issue](https://github.com/TrayNook/traynook/issues/new).
Tell us what you tried, what happened, and which versions of TrayNook and
macOS you’re using.

TrayNook never attaches diagnostics automatically. Review any copied report
before posting. It can include identifiers for affected apps.

TrayNook keeps up to seven days of [local diagnostic history](DIAGNOSTICS.md#retention-and-storage)
within a 1 MiB limit. It records operation outcomes, scan failures, timing,
and affected apps’ bundle and process identifiers. It excludes item labels,
window titles, images, and input contents. This history stays on your Mac
and is excluded from copied reports.
