#!/bin/bash
# Check the uploaded assets before handing the draft to the maintainer.
set -euo pipefail

tag=$1
commit=$2
expected=$3
verified=$("$(dirname "$0")/verify-release-tag.sh" "$tag")
if [[ "$verified" != "$commit" ]]; then
    echo "::error::Release tag moved since the build." >&2
    exit 1
fi

# Read GitHub's asset digests from the REST response, including for drafts.
id=$(gh release view "$tag" --json databaseId --jq .databaseId)
[[ "$id" =~ ^[0-9]+$ ]]
gh api "repos/$GITHUB_REPOSITORY/releases/$id" |
    jq -e --arg tag "$tag" --argjson expected "$expected" '
        .draft and .tag_name == $tag and .prerelease == ($tag | contains("-"))
        and (.assets | length) == ($expected | length)
        and all(.assets[]; .state == "uploaded" and .digest != null and .digest == $expected[.name])
    ' >/dev/null || {
    echo "::error::Draft status, tag, or asset digests do not match the build." >&2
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
if [[ "$latest" == true ]]; then
    echo 'For this new stable release, select **Set as the latest release** when publishing.'
elif [[ "$tag" == *-* ]]; then
    echo 'Keep **Set as a pre-release** checked when publishing.'
else
    echo 'A newer stable version exists. Leave **Set as the latest release** unchecked.'
fi >> "$GITHUB_STEP_SUMMARY"
