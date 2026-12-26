#!/bin/bash
# Sign locally with the maintainer's key. Never send it to Actions.
set -euo pipefail

tag=${1:-}
scripts=$(cd "$(dirname "$0")" && pwd)
"$scripts/release-metadata.sh" "$tag" >/dev/null
key="${TRAYNOOK_TAG_KEY_FILE:-$HOME/Library/Application Support/TrayNook Release/traynook-tag}"
commit=$(git rev-parse HEAD)
if [[ $# != 1 || -n "$(git status --porcelain)" ||
      "$commit" != "$(git ls-remote --exit-code origin refs/heads/master | cut -f1)" ]]; then
    echo "Tag from a clean checkout at the current origin/master commit." >&2
    exit 1
fi
if git show-ref --verify --quiet "refs/tags/$tag" || [[ -n "$(git ls-remote origin "refs/tags/$tag")" ]]; then
    echo "$tag already exists. Rebuild the existing tag from Actions without moving it." >&2
    exit 1
fi
git -c gpg.format=ssh -c user.signingkey="$key" tag -s -m "TrayNook ${tag#v}" "$tag" "$commit"
git push origin "refs/tags/$tag"
