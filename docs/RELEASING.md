# Releasing TrayNook

## Release from GitHub Actions

After the [one-time setup](#github-setup), open
[Actions → Release → Run workflow](https://github.com/TrayNook/traynook/actions/workflows/release.yaml).
Select `master`, enter a tag such as `v1.1.0` or `v1.1.0-rc.1`, and leave **Publish**
enabled. The same run signs the tag, tests and builds the universal app, creates
a draft, waits for review, publishes it and updates the Homebrew tap. Check the
draft linked in the run summary before approving **release-publish**. Leave
**Publish** unchecked to stop at the draft.

To start the same workflow from the command line, substitute the intended tag in this example.

```sh
gh workflow run release.yaml --repo TrayNook/traynook --ref master -f tag=v1.1.0 -f publish=true
```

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

Allow the source workflows to use
`contents: write` for tags and releases. In the source repository's
[environment settings](https://github.com/TrayNook/traynook/settings/environments),
configure the four environments below. Use selected deployment branches and tags.
Keep private keys and the tap token in the corresponding environments.

| Environment | Allowed refs | Configuration |
| --- | --- | --- |
| `release-tag` | `master` and tags `v*` | Secret `TRAYNOOK_TAG_SIGNING_KEY` and variable `TRAYNOOK_TAG_EMAIL` for creating new signed tags |
| `release` | `master` and tags `v*` | Required maintainer reviewer, [Sparkle keys](#update-signing-setup), optional [Apple credentials](#optional-apple-setup-for-notarized-releases) |
| `release-publish` | `master` | Required maintainer reviewer to approve the finished draft. No secrets |
| `homebrew` | `master` and tags `v*` | [Tap token](#homebrew-setup) with write access to the tap only |

For the Release button, generate a **dedicated SSH signing key** outside the
repository. Use an account with a verified GitHub email. Register the public key
as a [signing key](https://github.com/settings/keys) on that account. Set
`TRAYNOOK_TAG_EMAIL` to its verified email and upload the unencrypted private key
to `release-tag`. Keep it separate from login keys and Sparkle keys. For example,
run these commands once in a secure directory with no existing `traynook-tag` file.

```sh
ssh-keygen -t ed25519 -N '' -f ./traynook-tag -C 'TrayNook release tags'
gh ssh-key add ./traynook-tag.pub --type signing --title 'TrayNook releases'
gh secret set TRAYNOOK_TAG_SIGNING_KEY --repo TrayNook/traynook --env release-tag < ./traynook-tag
gh variable set TRAYNOOK_TAG_EMAIL --repo TrayNook/traynook --env release-tag --body 'YOUR_VERIFIED_EMAIL'
```

Protect `master` and configure a tag ruleset blocking updates and deletion of
`v*`. Allow GitHub Actions to create tags. Restrict signing to trusted maintainers
with environment reviewers. A maintainer can also push a signed annotated tag
directly to prepare a draft without the automation key. The workflow verifies
the GitHub signature and checks that the tag points directly to a commit on
`master`. Existing tags never move.

The default `TRAYNOOK_DISTRIBUTION` is `adhoc`. To enable the optional Apple
path, set that variable to `notarized` on the repository or `release` environment.
Configure the Sparkle keys in both modes.

With GitHub CLI signed in to an account that can inspect environments and
secret names, run this read-only check from the source checkout.

```sh
Scripts/check-release-setup.sh
```

It checks repository visibility, workflow status, deployment restrictions,
reviewers, and required variable and secret names. It cannot validate the
private key contents, allowed ref patterns, ruleset exceptions, or the token's
effective push rights. Use a draft run to verify signing and a published
prerelease to exercise the full tap path without advancing the stable channel.

## Optional Apple setup for notarized releases

Skip this section for the default `adhoc` mode.

1. Export your **Developer ID Application** certificate together with its private
   key from Keychain Access as a password-protected `.p12`. Create a **team** App
   Store Connect API key for notarization and download its `.p8` file. This
   workflow uses the team key's issuer ID; individual API keys are not supported
   by this configuration.
2. Add the following environment secrets in GitHub Settings → Environments →
   `release`. Copy base64 file contents directly to the secret field, for example
   with `base64 -i /path/to/export.p12 | pbcopy`; use the same command for `.p8`.
   Base64 is only an encoding: keep both source files and encoded values private.

| Environment secret | Value |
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

Configure update trust before the first public build. Sparkle's Ed25519 archive-signing key
is required in both distribution modes and is independent of optional Apple
Developer ID and notarization credentials. Use the tools from the pinned Sparkle
2.10.0 artifact after resolving the Swift package. See
[Sparkle's setup guide](https://sparkle-project.org/documentation/).

Run the following locally as the release maintainer. `generate_keys` creates a
key in the login Keychain on first use and otherwise reuses the existing key for
this account. Its output is the public key, not the private key.

```sh
sparkle_tools="$PWD/.build/artifacts/sparkle/Sparkle/bin"
"$sparkle_tools/generate_keys" --account io.github.mahenzon.TrayNook
```

Copy the printed public key into the repository or `release` environment
**variable** `TRAYNOOK_UPDATE_PUBLIC_KEY`. Packaging embeds it as `SUPublicEDKey`.
Back up the private key securely. To give the protected GitHub release job the
same private key without printing it, export it into a restricted file outside
the repository and upload the file directly:

```sh
umask 077
update_key_dir="$HOME/Library/Application Support/TrayNook Release"
mkdir -p "$update_key_dir"
"$sparkle_tools/generate_keys" --account io.github.mahenzon.TrayNook \
  -x "$update_key_dir/ed25519-private-key"
gh secret set TRAYNOOK_UPDATE_PRIVATE_KEY --repo TrayNook/traynook \
  --env release < "$update_key_dir/ed25519-private-key"
```

`TRAYNOOK_UPDATE_PRIVATE_KEY` is a protected `release` environment **secret**.
Use the exported base64 text file contents as-is: neither decode them to binary
nor add another base64 layer. `sign_update --ed-key-file` expects that text. Never echo,
log, paste into a command argument, or commit the private key. Keep its backup
outside the repository. The release job writes a temporary restricted key file,
signs the exact final ZIP and appcast, and removes the key file during cleanup.

The release script captures both output streams from `sign_update` because
malformed-key diagnostics can contain secret material. It independently verifies
the ZIP signature against `TRAYNOOK_UPDATE_PUBLIC_KEY` and uses Sparkle to sign
and verify the XML before publication. Editing either file breaks verification.
Back up the key before shipping. Losing it prevents future in-app updates for
ad-hoc builds.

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

1. Update [the changelog](../CHANGELOG.md), merge the intended changes into
   `master` and complete the [native checks](#native-acceptance-checks).
2. Run **Release** from `master` as described [above](#release-from-github-actions).
   New tags sign the commit selected when the run begins. Existing tags use their
   verified commit. Accepted forms are `vMAJOR.MINOR.PATCH` with an optional
   `-alpha.N`, `-beta.N` or `-rc.N` suffix. Numbers have no leading zeros and `N`
   is positive. For a manually signed draft, `git tag -s v1.1.0-alpha.1 -m "TrayNook 1.1.0 alpha 1"`
   followed by `git push origin v1.1.0-alpha.1` also starts the build.
3. Open GitHub Actions → **Release**, check tag validation, and approve the
   `release` environment deployment. The signing job tests, cross-compiles
   `arm64` and `x86_64`, combines them into a Universal 2 app, ad-hoc signs and
   verifies it by default, smoke tests, signs the final stable ZIP and appcast
   with the update key, and creates the draft release. Explicit `notarized`
   mode uses Developer ID with Hardened Runtime, notarizes, staples, and checks
   Gatekeeper before ZIP signing.
4. Open the draft linked in the run summary. Review the stable appcast when
   present. Download the ZIP and checksum; run
   `shasum -a 256 -c TrayNook-1.1.0-alpha.1.zip.sha256` in their directory. Test
   the downloaded app on available systems and record exact macOS builds,
   architectures, hardware, display configurations, acceptance results, and known
   limitations in the release notes. State the actual `TrayNookDistribution`
   mode and that compatibility is best effort. For ad-hoc releases, explain
   manual Open Anyway approval and possible Accessibility reapproval after updates.
   Test a manual check and review Sparkle’s release notes. Verify automatic
   checks can be disabled independently of a manual check. With two builds,
   test installation on quit and relaunch, then repeat with automatic installation
   disabled and verify Sparkle offers a choice. Check Accessibility and Screen
   Recording after the upgrade. Run `Scripts/test-update-feed.sh` to check that
   changes to either the archive or feed are rejected.
5. Save reviewed notes as a draft. For a **Publish** run, approve
   `release-publish` in Actions. The job rechecks the verified commit, draft
   status, prerelease flag, exact asset names and GitHub SHA-256 digests before
   publication. The run calls the tap workflow directly because events generated
   by [`GITHUB_TOKEN`](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)
   do not start a second release workflow. For a draft-only run, use GitHub
   Releases to publish manually. Keep **Latest** off for older versions.
   A manual publication triggers the tap workflow through `release.published`.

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
  validated commit in the protected release environment with the update-signing
  credentials. Apple credentials are required only in `notarized` mode.
  Hosted-runner success does not establish native Accessibility, Screen Recording, Intel execution, or
  compatibility on untested OS/hardware combinations.
- Rerun a failed **Release** run from Actions after fixing credentials or a
  transient service problem. Reruns retain the same build number. An
  existing draft receives replacement ZIP/checksum and stable appcast assets
  and retains edited notes. A published release's assets are never replaced; release changed code
  under a new version tag, with a new workflow run and build number.

## Homebrew setup

1. Create a fine-grained personal access token owned by your GitHub account,
   with `TrayNook` as resource owner. Select only `homebrew-tap` and grant
   **Contents → Read and write**. Complete organization approval if required.
2. In `TrayNook/traynook`, create an environment named **`homebrew`**. Add the
   token there as the secret **`HOMEBREW_TAP_TOKEN`**. Allow this environment
   from the default branch and protected `v*` release tags. Add a maintainer
   reviewer if tap publication should require approval.
3. Ensure the token's account can push to the tap's `master` branch. If a tap
   ruleset requires pull requests, allow this automation account to bypass it
   for generated cask updates.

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
`TrayNook/homebrew-tap`. The token is available only to the publish job.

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
brew install --cask traynook/tap/traynook@1.1.0-rc.1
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
export TRAYNOOK_UPDATE_PUBLIC_KEY="$("$sparkle_tools/generate_keys" --account io.github.mahenzon.TrayNook -p)"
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
