<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="output/imagegen/v3/traynook-twilight.png">
    <img src="output/imagegen/v3/traynook-naptime.png" width="640"
         alt="TrayNook — Keep your Mac’s menu bar tidy. A red panda naps above the dropdown.">
  </picture>
</p>

<p align="center">
  Keep your favorite icons in sight.<br>
  Tuck the rest into a dropdown, one click away.
</p>

<p align="center">
  <a href="https://github.com/TrayNook/traynook/releases/latest">Download for Mac</a> ·
  <a href="https://traynook.mahenzon.ru/#desktop-demo">Try the demo</a> ·
  <a href="#install">Homebrew</a><br>
  <sub>Free and open source · macOS 13 or later · Intel and Apple silicon</sub>
</p>

## Install

In the [latest release](https://github.com/TrayNook/traynook/releases/latest),
download the TrayNook ZIP under **Assets**. Unzip it and drag **TrayNook**
to **Applications**. If you prefer Homebrew, run this in Terminal.

```sh
brew install --cask traynook/tap/traynook
```

If macOS can’t verify TrayNook, check the release notes for signing details
and read [Apple’s guide](https://support.apple.com/en-us/102445).

## Start with one icon

1. Open TrayNook and click **Allow Accessibility…** so it can move icons and
   open their menus. Enable TrayNook in **System Settings → Privacy & Security → Accessibility**.
2. In **Settings → Layout**, choose **Dropdown** beside an app you use occasionally.
3. Click the tray in your menu bar, then the app icon. Its usual menu opens.

Want it back? Click the gear in the dropdown and choose **Menu Bar** beside
the app. Choose **Always Hidden** to hide it from both places. Your changes
save automatically.

<details>
<summary>Permissions, privacy and updates</summary>

**Accessibility** is all you need to organize icons. **Screen Recording**
is optional. It lets you use menu bar symbols in place of app icons.

Your layout stays on your Mac. TrayNook sends no analytics, app lists, or
screenshots. It checks GitHub for updates by default and can install them
when you quit. You can change both settings in **Settings → General → Updates**.

</details>

[User guide](docs/USER_GUIDE.md) · [Report a problem](https://github.com/TrayNook/traynook/issues/new) ·
[Build from source](docs/DEVELOPMENT.md#build-and-run) · [Help translate](TRANSLATING.md) · [MIT license](LICENSE)
