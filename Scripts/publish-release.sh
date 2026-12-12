#!/bin/bash
# Publish only the draft built by this workflow. Maintainers may edit its notes.
set -euo pipefail

tag=$1
commit=$2
expected=$3
verified=$("$(dirname "$0")/verify-release-tag.sh" "$tag")
if [[ "$verified" != "$commit" ]]; then
    echo "::error::Release tag moved since the build." >&2
    exit 1
fi

# GitHub creates missing environments without approval rules. Fail closed if
# the draft review gate wasn't configured before enabling one-run publication.
gh api "repos/$GITHUB_REPOSITORY/environments/release-publish" |
    jq -e 'any(.protection_rules[]; .type == "required_reviewers" and (.reviewers | length > 0))' >/dev/null || {
    echo "::error::Configure a required reviewer on the release-publish environment." >&2
    exit 1
}

gh release view "$tag" --json isDraft,tagName,isPrerelease,assets |
    jq -e --arg tag "$tag" --argjson expected "$expected" '
        .isDraft and .tagName == $tag and .isPrerelease == ($tag | contains("-"))
        and (.assets | length) == ($expected | length)
        and all(.assets[]; .state == "uploaded" and .digest != null and .digest == $expected[.name])
    ' >/dev/null || {
    echo "::error::Draft status, tag, or asset digests no longer match the reviewed build." >&2
    exit 1
}

# Sparkle follows /releases/latest/download/appcast.xml. A backfill or a
# prerelease must never take that URL away from a newer stable build.
latest=false
if [[ "$tag" != *-* ]]; then
    latest=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
        --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name' |
        python3 -c '
import sys
def version(tag):
    return tuple(map(int, tag.strip().removeprefix("v").split(".")))
current = version(sys.argv[1])
print(str(all(version(line) < current for line in sys.stdin)).lower())
' "$tag")
fi
gh release edit "$tag" --tag "$tag" --verify-tag --draft=false --latest="$latest"
