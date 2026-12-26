# Releasing TrayNook

## Release from GitHub Actions

A maintainer pushes a signed version tag. [Release](https://github.com/TrayNook/traynook/actions/workflows/release.yaml)
builds the verified commit, checks the uploaded files and leaves a draft.
Review it under [Releases](https://github.com/TrayNook/traynook/releases) and click
**Publish release**. That starts the [Homebrew tap workflow](https://github.com/TrayNook/traynook/actions/workflows/homebrew-tap.yaml).
See [one-time setup](#configure-github-in-the-browser) and [publication](#publish-from-the-browser).

Every published version gets an installable `traynook@VERSION` cask. The
unversioned `traynook` cask and Sparkle feed follow the newest stable release.
See [installing a specific version](#install-or-switch-versions) and
[retrying a tap update](#preview-or-retry-an-existing-release).

## Repositories

Both [TrayNook/traynook](https://github.com/TrayNook/traynook) and
[TrayNook/homebrew-tap](https://github.com/TrayNook/homebrew-tap) must be public
and use `master` for tap publication. Enable Actions on both. The macOS bundle identifier is
`io.github.mahenzon.TrayNook`. Enable Issues on the source repository for
**Settings → General → Diagnostics → Report a Problem…**. The app opens the
[issue composer](https://github.com/TrayNook/traynook/issues/new) without attaching diagnostics.

Maintain the tap README, license and CI in the separate tap repository.
The release workflow pushes only generated casks. Keep each ZIP and checksum
on its original GitHub release so historical casks remain installable.

## Distribution modes

Public prereleases and stable releases default to **free ad-hoc distribution**
through GitHub Releases and the owner-maintained `TrayNook/homebrew-tap`. This
mode requires no Apple account. The app and its nested code use ad-hoc
signatures. Sparkle uses independent Ed25519 signatures for the update archive
and feed.

| `TRAYNOOK_DISTRIBUTION` | App verification | Apple credentials |
| --- | --- | --- |
| `adhoc` (default) | Universal 2 packaging, strict code-signature integrity, SHA-256, and Ed25519 update signature | None |
| `notarized` | Developer ID, Hardened Runtime, notarization, stapled ticket, and Gatekeeper acceptance, plus the same integrity checks | Paid Apple Developer Program identity and notarization credentials |

Packaging records the actual mode in the app's `TrayNookDistribution` Info.plist
key. Release notes identify the mode and exact environments tested. Ad-hoc
releases must not claim notarization or automatic Gatekeeper acceptance.
If macOS blocks the app, the user can approve it manually using **System Settings
→ Privacy & Security → Open Anyway** after attempting to open it; see
[Apple's opening instructions](https://support.apple.com/en-us/102445).
Ad-hoc signature changes can require Accessibility approval again after an update.
Do not disable Gatekeeper or SIP, or remove quarantine attributes.

The custom tap is distinct from the official `homebrew/cask` repository.
[Official Cask acceptance](https://docs.brew.sh/Acceptable-Casks) requires passing
its Gatekeeper checks; the free custom-tap lane does not claim official acceptance.
Developer ID and notarization remain an optional paid route for standard
Gatekeeper acceptance; see [Apple's Developer ID guide](https://developer.apple.com/developer-id/).

## GitHub setup

### Configure GitHub in the browser

The default configuration needs two **repository secrets** on
[TrayNook/traynook → Settings → Secrets and variables → Actions](https://github.com/TrayNook/traynook/settings/secrets/actions).
Click **New repository secret**, enter the name and value and click **Add secret** for each.

| Secret name | Value | Used for |
| --- | --- | --- |
| `HOMEBREW_TAP_TOKEN` | [Fine-grained token scoped to the tap](#homebrew-setup) | Pushing casks after publication |
| `TRAYNOOK_UPDATE_PRIVATE_KEY` | Contents of the exported [Sparkle key](#update-signing-setup) | Signing stable updates |

You can build a prerelease draft before adding either secret. Add the tap token
before publishing it. Add the Sparkle secret before pushing the first stable tag.
No deployment environments, deploy keys, GitHub variables or Apple credentials are
needed for the default build. Repository secrets can be referenced by other workflows
in this repository. Grant write access only to trusted maintainers and review workflow
changes carefully.

The tag signing key stays on the maintainer's Mac. Register only its public half
(`traynook-tag.pub`) under [personal SSH keys](https://github.com/settings/keys)
→ **New SSH key** → **Signing Key**. Use a [verified Git email](https://github.com/settings/emails).
Protect `master` and restrict creation, updates and deletion of `v*` tags to trusted maintainers.
An optional read-only check, `Scripts/check-release-setup.sh`, checks workflow status
and secret names with an authenticated GitHub CLI. It cannot inspect secret values.

### Publish from the browser

1. After the maintainer pushes the signed tag, wait for **Verify the draft for manual
   publication** in [Release](https://github.com/TrayNook/traynook/actions/workflows/release.yaml)
   to pass. If needed, use **Run workflow** from `master` with an **existing signed tag**
   to rebuild an unpublished draft. This never creates or moves a tag.
2. Open [Releases](https://github.com/TrayNook/traynook/releases), open the draft,
   review the notes, test the ZIP and check the SHA-256 file. A stable draft also
   includes the signed `appcast.xml`. Keep **Set as a pre-release** selected for
   candidates such as `v1.1.0-rc.2`. Select **Set as the latest release** only for
   the newest stable version, since that controls the Sparkle feed.
3. Click **Publish release**. Wait for [Homebrew tap](https://github.com/TrayNook/traynook/actions/workflows/homebrew-tap.yaml)
   and the [tap checks](https://github.com/TrayNook/homebrew-tap/actions) to pass.
   [Retry a tap update](#preview-or-retry-an-existing-release) independently if necessary.
4. Check [Casks](https://github.com/TrayNook/homebrew-tap/tree/master/Casks).
   The candidate adds only `traynook@1.1.0-rc.2.rb`. The first stable release `v1.1.0`
   adds `traynook.rb` and `traynook@1.1.0.rb` and keeps the candidate available.

### Prepare and test on the maintainer's Mac

Use Xcode 26.2. With the original Sparkle identity in the login Keychain, run
the following commands at the repository root.

```sh
Scripts/test.sh
Scripts/setup-release.py --local
Scripts/release-local.sh
```

Local setup creates a missing tag signing key and exports a missing Sparkle backup.
It checks both against their public keys. Use `Scripts/setup-release.py --check-local`
to check existing keys without creating any. The local rehearsal leaves GitHub unchanged.
It briefly closes and restores this checkout's inactive TrayNook Dev for AppKit tests.
Check the ZIP, checksum, signed appcast and generated casks in `dist/rehearsal-VERSION.*/`.
To test a prerelease without a feed, use `Scripts/release-local.sh v1.1.0-rc.2`.

## Optional Apple setup for notarized releases

Skip this section for the default `adhoc` mode. To opt in, set the repository
variable `TRAYNOOK_DISTRIBUTION` to `notarized` once the credentials are ready.

1. Export your **Developer ID Application** certificate together with its private
   key from Keychain Access as a password-protected `.p12`. Create a **team** App
   Store Connect API key for notarization and download its `.p8` file. This
   workflow uses the team key's issuer ID; individual API keys are not supported
   by this configuration.
2. Add the following repository secrets in GitHub Settings → Secrets and variables →
   Actions. Copy base64 file contents directly to the secret field, for example
   with `base64 -i /path/to/export.p12 | pbcopy`; use the same command for `.p8`.
   Base64 is only an encoding: keep both source files and encoded values private.

| Repository secret | Value |
| --- | --- |
| `DEVELOPER_ID_CERTIFICATE_BASE64` | Base64 of the `.p12` containing exactly one valid Developer ID Application identity and its private key |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | Password used when exporting the `.p12` |
| `APP_STORE_CONNECT_API_KEY_BASE64` | Base64 of the team API key's `.p8` file |
| `APP_STORE_CONNECT_KEY_ID` | API key ID |
| `APP_STORE_CONNECT_ISSUER_ID` | Team API key issuer ID |

Only the `notarized` job path imports Apple signing credentials into a disposable
keychain on a GitHub-hosted runner. Cleanup removes that keychain and decoded
credential files on success or failure. The `adhoc` path does not import Apple
credentials or create a signing keychain. Never commit certificates, private
keys, passwords, or certificate identifiers.

## Update-signing setup

The release workflow embeds [the public key](../Support/SparklePublicKey.txt) as
`SUPublicEDKey` in the app. Stable builds sign the ZIP and feed with the matching
private key. In Finder press **Shift–Command–G** and open
`~/Library/Application Support/TrayNook Release/`. Copy the contents of
`ed25519-private-key` into the repository secret `TRAYNOOK_UPDATE_PRIVATE_KEY`
as plain text, with no extra encoding. Replace the clipboard contents afterwards.
Keep an encrypted backup separate from the Mac. Never put the key into chat, Git,
command arguments or logs. The tag key can be replaced independently.

Sparkle stores the key under `io.github.mahenzon.TrayNook` in the login Keychain.
After changing Macs, use the original export with Sparkle's [key import tool](https://sparkle-project.org/documentation/)
before running local setup. The project already has a trusted public key.
Losing the private key prevents future in-app updates for existing ad-hoc builds.
Sparkle's signing diagnostics are kept private and each signed ZIP is checked
against the public key. The feed is verified before upload.

The workflow publishes `appcast.xml` alongside the stable ZIP and checksum. The
app uses the pinned HTTPS feed at
`https://github.com/TrayNook/traynook/releases/latest/download/appcast.xml`.
Prereleases do not advance this stable feed. Before publishing, confirm the
appcast references that release's immutable versioned ZIP URL, numeric build,
minimum OS `13.0`, Ed25519 signature, and exact length. Its description comes from
the entire [changelog](../CHANGELOG.md) as plain text. Keep only the notes for
the version being packaged there. Save past notes on GitHub Releases.
Sparkle verifies the feed and checks the archive signature before extraction.
Never replace a published ZIP or reuse a build number. Issue a new version.
The SHA-256 checksum serves manual and Homebrew verification.

## Native acceptance checks

Follow the [verification guide](DEVELOPMENT.md#verification) in a logged-in
macOS session. Quit any other TrayNook instance before the native checks.

- Grant Accessibility and confirm that Layout discovers running apps. Reorder
  items, move them across all three sections and verify saved placements
  after relaunch.
- Check the app-icon fallback without Screen Recording. With permission,
  enable menu-bar glyphs and check the dropdown again.
- Open a source item's primary and secondary menus. Check that other hidden
  items stay concealed and that the selected item returns after dismissal.
- Exercise interrupted moves, **Stop and Show All** and **Resume Layout**.
  Check restoration after quitting. Record any cases where macOS refused a
  move or the user needed to retry it.
- Record the macOS build, architecture, hardware, displays and results for
  each environment tested. Describe skipped checks and known limitations.
  Follow [ADR 0002](adr/0002-support-current-stable-macos-releases.md) for
  best-effort compatibility. Use a prerelease while acceptance is incomplete.

## Prepare a release

1. Set `CFBundleShortVersionString` in [Info.plist](../Support/Info.plist) and the
   heading and notes in [the changelog](../CHANGELOG.md). Merge to `master` and complete
   the [native checks](#native-acceptance-checks).
2. From a clean checkout at the tip of `origin/master`, the maintainer runs
   `Scripts/create-release-tag.sh v1.1.0-rc.2` for a candidate or
   `Scripts/create-release-tag.sh v1.1.0` for stable. The script signs locally
   and pushes only the named tag. Subsequent releases use a new version such as
   `v1.1.1`. Accepted suffixes are `-alpha.N`, `-beta.N` and `-rc.N` with positive N.
3. [Review and publish the draft](#publish-from-the-browser). Test on available
   systems and record hardware, display configuration, macOS build and limitations
   in the release notes. Check installation on quit and relaunch, update preferences
   and macOS privacy grants. Run `Scripts/test-update-feed.sh` to check that changes
   to either the archive or feed are rejected.

For `v1.1.0-alpha.1`, the assets are `TrayNook-1.1.0-alpha.1.zip` and
`TrayNook-1.1.0-alpha.1.zip.sha256`. The app's marketing version is `1.1.0`;
its numeric build is the **Release workflow's run number**. Preserve this workflow
and its run sequence. Before distributing from a replacement workflow or a
repository with previous public builds, ensure its run number exceeds the last
distributed build. Local development builds use a separate bundle identity.

## CI coverage and reruns

- [ci.yaml](../.github/workflows/ci.yaml) runs packaging regression checks, Swift
  tests, a development build, and the packaged app smoke test on `macos-15-intel` for
  branch pushes, pull requests, and manual runs. It uploads no app artifacts and
  needs no Apple or update-signing secrets. The release regression test uses
  local Git remotes, a disposable signing key and simulated GitHub responses.
  A separate Linux job builds the landing page and checks the interactive demo
  and Homebrew controls in Chrome.
- [release.yaml](../.github/workflows/release.yaml) supports manual runs and signed tag
  pushes. It validates the tag without Apple credentials, then builds the exact
  validated commit. Only stable builds load the Sparkle private key. Apple credentials are required only in `notarized` mode.
  Hosted-runner success does not establish native Accessibility, Screen Recording, Intel execution, or
  compatibility on untested OS/hardware combinations.
- Rerun a failed **Release** run from Actions after fixing credentials or a
  transient service problem. Reruns retain the same build number. An
  existing draft receives replacement ZIP/checksum and stable appcast assets
  and retains edited notes. A published release's assets are never replaced; release changed code
  under a new version tag, with a new workflow run and build number.

## Homebrew setup

1. Open [New fine-grained token](https://github.com/settings/personal-access-tokens/new?name=TrayNook+Homebrew&target_name=TrayNook&contents=write).
   Set **Resource owner** to **TrayNook**. Select **Only select repositories**
   and choose **homebrew-tap**. Grant only **Contents → Read and write** plus
   GitHub's automatic metadata access. Choose an expiration, generate the token
   and complete organization approval if required.
2. Add the token as `HOMEBREW_TAP_TOKEN` under [the app repository's Actions secrets](https://github.com/TrayNook/traynook/settings/secrets/actions).
   Renew it before expiration. Its owner needs push access to the tap's `master` branch.
   The built-in workflow token is scoped to the app repository.

The [Homebrew workflow](../.github/workflows/homebrew-tap.yaml) runs for each
published release, including prereleases. It checks that the source repository is
public, the release is published, and its signed annotated tag is verified by
GitHub and points into the default branch history. It downloads the ZIP and
checksum, verifies their SHA-256, and generates a versioned `traynook@VERSION`
cask. Stable releases also generate the unversioned candidate.

A macOS runner creates a temporary tap, trusts it with
`brew trust --tap traynook/ci`, and runs style, strict audit and installation checks for each candidate. Both modes verify
the SHA-256, Universal 2 app, and strict code-signature integrity. The app's
actual `TrayNookDistribution` value selects additional checks: only a `notarized`
artifact must pass stapler and Gatekeeper checks. Ad-hoc artifacts retain the
normal macOS approval flow; the workflow does not remove quarantine or disable
security protections. After the applicable checks pass, the publish job updates
`TrayNook/homebrew-tap`. Only the publish job receives the tap credential.

The formula-name conflict check uses Homebrew's official API. The remaining
strict audit runs with `--except token_conflicts` to avoid downloading the full
`homebrew/core` Git history for that same lookup. API failures stop the check.

An alpha, beta or release candidate only adds a pinned cask. Older stable
versions can be backfilled without moving the default cask backwards. Existing
versioned files are immutable. Replaying identical content creates no commit.
On a concurrent push, the job fetches the latest tap and recalculates the
changes, with up to three push attempts. Never force-push generated casks.

### Preview or retry an existing release

Open Actions → **Homebrew tap → Run workflow** on the default branch. Enter a
published tag such as `v1.1.0` or `v1.1.0-beta.2`. Leave **publish** off to run the checks
and download the generated cask artifact. Enable **publish** to update the tap.
Use a new dispatch after changing the workflow so the new run uses the fix.

If the app is already published, use this workflow to repair a failed tap
update. The existing ZIP and checksum are reused.

### Install or switch versions

After the first stable publication, install and upgrade with Homebrew.

```sh
brew install --cask traynook/tap/traynook
brew upgrade --greedy traynook
```

To see all published versions, browse the [tap](https://github.com/TrayNook/homebrew-tap)
or run `brew tap traynook/tap`, `brew update` and `ls "$(brew --repository traynook/tap)/Casks"`.

All versions install `TrayNook.app`. To switch, quit the app and uninstall
the current cask without `--zap` to preserve your layout and preferences.
For example, once the release candidate below is available, run

```sh
brew uninstall --cask traynook
brew install --cask traynook/tap/traynook@1.1.0-rc.2
```

Substitute a version listed in the tap. To stay on that version, turn off
**Automatically download and install updates** and **Check for updates
automatically** in **Settings → General → Updates**. To disable background
checks before launching a pinned version for the first time, run
`defaults write io.github.mahenzon.TrayNook SUEnableAutomaticChecks -bool false`.

Before uninstalling, turn off Launch at Login in TrayNook Settings and quit the
app. Then run `brew uninstall traynook`. Adding `--zap`
erases the production layout and preferences. Reset Layout preserves Sparkle
preferences. macOS privacy approvals are managed in System Settings.

### Generate a cask locally

Given a release ZIP and its checksum from `Scripts/release.sh`, run

```sh
python3 Scripts/homebrew-cask.py --version 1.1.0 \
  --archive dist/TrayNook-1.1.0.zip \
  --checksum dist/TrayNook-1.1.0.zip.sha256 \
  --casks dist/Casks
Scripts/test-homebrew-cask.sh
Scripts/test-release-workflow.sh
```

The generator verifies the archive and writes the pinned cask and, when
applicable, the current stable cask. The workflow uses the separate tap
checkout as the destination.

## Local release equivalent

With the update keys configured above, the default local release is free and
ad-hoc signed:

```sh
export TRAYNOOK_UPDATE_PUBLIC_KEY="$(cat Support/SparklePublicKey.txt)"
update_key_dir="$HOME/Library/Application Support/TrayNook Release"
export TRAYNOOK_UPDATE_PRIVATE_KEY_FILE="$update_key_dir/ed25519-private-key"
TRAYNOOK_VERSION=1.1.0 TRAYNOOK_BUILD=2 Scripts/release.sh
```

Set `TRAYNOOK_DISTRIBUTION=adhoc` explicitly if desired. For the optional paid
mode, set `TRAYNOOK_DISTRIBUTION=notarized` and provide
`TRAYNOOK_SIGNING_IDENTITY` plus `TRAYNOOK_NOTARY_PROFILE`, or use the existing
positional form:

```sh
TRAYNOOK_DISTRIBUTION=notarized Scripts/release.sh 'Developer ID Application: …' notary-profile
```

When `TRAYNOOK_DISTRIBUTION` is unset, supplying the legacy identity/profile
arguments selects `notarized`; no arguments selects `adhoc`. An explicitly set
mode takes precedence.

For a prerelease, also set `TRAYNOOK_RELEASE_VERSION=1.1.0-alpha.1`.
`TRAYNOOK_VERSION` stays numeric and must match the prerelease's base version.
`TRAYNOOK_NOTARY_KEYCHAIN` optionally selects the keychain containing the stored
notarytool profile in `notarized` mode. `TRAYNOOK_UPDATE_PRIVATE_KEY_FILE` selects
the restricted Sparkle-exported Ed25519 private-key text file, without base64 decoding.
Every production build requires the public key; local stable releases also
require the private-key file, while local prereleases do not publish an appcast.
The GitHub workflow loads the protected private key only for stable releases.
Local stable packaging produces the final ZIP, checksum,
and appcast in `dist/` without publishing. A configured public key is required;
never substitute the private key into `TRAYNOOK_UPDATE_PUBLIC_KEY`.
