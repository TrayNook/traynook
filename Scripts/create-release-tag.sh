#!/bin/bash
# Called only by the protected manual release job, on the default branch.
set -euo pipefail

tag=$1
"$(dirname "$0")/release-metadata.sh" "$tag" >/dev/null
if git show-ref --verify --quiet "refs/tags/$tag"; then
    echo "$tag already exists. The next job will verify it without moving it."
    exit 0
fi
if [[ -z "${TRAYNOOK_TAG_SIGNING_KEY:-}" || -z "${TRAYNOOK_TAG_EMAIL:-}" ]]; then
    echo "::error::Set TRAYNOOK_TAG_SIGNING_KEY and TRAYNOOK_TAG_EMAIL in release-tag, or push a signed tag." >&2
    exit 1
fi
umask 077
key=$(mktemp "$RUNNER_TEMP/traynook-tag.XXXXXX")
trap 'rm -f "$key"' EXIT
printf '%s\n' "$TRAYNOOK_TAG_SIGNING_KEY" > "$key"
unset TRAYNOOK_TAG_SIGNING_KEY
git -c user.name="TrayNook Releases" -c user.email="$TRAYNOOK_TAG_EMAIL" \
    -c gpg.format=ssh -c user.signingkey="$key" tag -s -m "TrayNook ${tag#v}" "$tag" HEAD
git push origin "refs/tags/$tag"
