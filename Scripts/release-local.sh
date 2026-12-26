#!/bin/bash
# Build the same distribution as Actions, without creating tags or publishing.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
version=$(plutil -extract CFBundleShortVersionString raw Support/Info.plist)
tag=${1-v$version}
if [[ $# -gt 1 ]]; then echo "Usage: Scripts/release-local.sh [vVERSION]" >&2; exit 2; fi
Scripts/release-metadata.sh "$tag" >/dev/null
release=${tag#v}
if [[ "${release%%-*}" != "$version" || "$(head -1 CHANGELOG.md)" != "# TrayNook $version" ]]; then
    echo "Match the tag, Info.plist and changelog version before building." >&2
    exit 1
fi

Scripts/setup-release.py --check-local
TRAYNOOK_UPDATE_PUBLIC_KEY=$(.build/artifacts/sparkle/Sparkle/bin/generate_keys --account io.github.mahenzon.TrayNook -p)
export TRAYNOOK_UPDATE_PUBLIC_KEY
export TRAYNOOK_UPDATE_PRIVATE_KEY_FILE="$HOME/Library/Application Support/TrayNook Release/ed25519-private-key"
export TRAYNOOK_VERSION="$version" TRAYNOOK_RELEASE_VERSION="$release" TRAYNOOK_LOCAL_RELEASE=1
Scripts/release.sh

# Keep each rehearsal separate, even when rebuilding the same unpublished tag.
output=$(mktemp -d "$root/dist/rehearsal-$release.XXXXXX")
mkdir "$output/release"
archive="TrayNook-$release.zip"
cp "dist/$archive" "dist/$archive.sha256" "$output/release/"
if [[ "$release" != *-* ]]; then cp dist/appcast.xml "$output/release/"; fi
(cd "$output/release" && shasum -a 256 -c "$archive.sha256")
python3 Scripts/homebrew-cask.py --version "$release" --archive "$output/release/$archive" \
    --checksum "$output/release/$archive.sha256" --casks "$output/cask"
for file in "$output/cask/"*.rb; do ruby -c "$file"; done
printf 'Local release and casks verified in %s\n' "$output"
