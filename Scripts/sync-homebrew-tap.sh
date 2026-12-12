#!/bin/bash
# Runs against the clean, disposable tap checkout in the publishing job.
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
version=$1
generated=$2
tap=$3
"$scripts/release-metadata.sh" "v$version" >/dev/null
archive="$generated/release/TrayNook-$version.zip"
pinned="Casks/traynook@$version.rb"
if [[ -n "$(git -C "$tap" status --porcelain)" ]]; then
    echo "Expected a clean tap checkout." >&2
    exit 1
fi

# Different versions can finish their macOS checks out of order. Recompute
# against the winner's tree after a rejected push, never force-push or merge.
for attempt in 1 2 3; do
    git -C "$tap" fetch origin refs/heads/master
    git -C "$tap" checkout --detach FETCH_HEAD
    python3 "$scripts/homebrew-cask.py" --version "$version" --archive "$archive" \
        --checksum "$archive.sha256" --casks "$tap/Casks"
    cmp "$tap/$pinned" "$generated/cask/traynook@$version.rb"
    git -C "$tap" add -- "$pinned"
    if [[ "$version" != *-* && -n "$(git -C "$tap" status --porcelain -- Casks/traynook.rb)" ]]; then
        cmp "$tap/Casks/traynook.rb" "$generated/cask/traynook.rb"
        git -C "$tap" add -- Casks/traynook.rb
    fi
    if git -C "$tap" diff --cached --quiet; then
        echo "The tap already includes TrayNook $version."
        exit 0
    fi
    git -C "$tap" -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
        commit -m "Add TrayNook $version"
    if git -C "$tap" push origin HEAD:refs/heads/master; then exit 0; fi
    echo "Push attempt $attempt failed." >&2
done
exit 1
