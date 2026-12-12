# TrayNook Homebrew tap

Install [TrayNook](https://github.com/TrayNook/traynook) from its own Homebrew tap.
The default cask tracks the newest stable release. Each stable, alpha, beta and
release candidate also has a versioned cask. Releases use ad-hoc signing by
default, with optional notarization.

## Install

After the first stable release is published, run

```sh
brew install --cask traynook/tap/traynook
```

If macOS blocks opening an ad-hoc build, use **System Settings → Privacy &
Security → Open Anyway** after trying to open it; see
[Apple's instructions](https://support.apple.com/en-us/102445). Updates may require
Accessibility approval again.

TrayNook targets stable macOS majors receiving current Apple security updates.
Its technical minimum is macOS 13.0; older installations have no compatibility
guarantee. Release notes list exact tested environments.

## Update

```sh
brew update
brew upgrade --greedy traynook
```

The app also offers **Check for Updates…** in General and the tray context menu.
Automatic checks default on; automatic downloads default off. Only an explicit
**Install & Relaunch** starts installation. You can keep using Homebrew upgrades.

## Uninstall

Turn off **Launch at Login** in TrayNook Settings and quit TrayNook before running

```sh
brew uninstall traynook
```

To also erase saved layout and preferences, use

```sh
brew uninstall --zap traynook
```

The optional cleanup removes the saved layout and preferences belonging to
`io.github.mahenzon.TrayNook`. It currently leaves downloaded update caches in
`~/Library/Caches/io.github.mahenzon.TrayNook/Updates`.

## Choose a version

Browse the cask files in this repository or list them locally after updating the tap.

```sh
brew tap traynook/tap
brew update
ls "$(brew --repository traynook/tap)/Casks"
```

All casks install `TrayNook.app`. To switch, quit the app and uninstall your
current cask without `--zap` to keep your layout and preferences. For example,
to switch from the default cask to version 1.0.0 once it is published, run

```sh
brew uninstall --cask traynook
brew install --cask traynook/tap/traynook@1.0.0
```

A prerelease uses its full version, such as `traynook/tap/traynook@1.1.0-rc.1`.
To stay on a particular version, turn off **Check automatically** and
**Automatically download updates** in TrayNook.

## Maintenance

The [release workflow](https://github.com/TrayNook/traynook/actions/workflows/release.yaml)
checks each ZIP and checksum, then adds a permanent `Casks/traynook@VERSION.rb`.
Only a newer stable version advances `Casks/traynook.rb`. The app archives remain
on [GitHub Releases](https://github.com/TrayNook/traynook/releases).
