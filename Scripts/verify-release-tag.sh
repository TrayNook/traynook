#!/bin/bash
set -euo pipefail

tag=$1
"$(dirname "$0")/release-metadata.sh" "$tag" >/dev/null
object=$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" \
    --jq '.object | select(.type == "tag") | .sha')
if [[ ! "$object" =~ ^[a-f0-9]{40}$ || "$object" != "$(git rev-parse "refs/tags/$tag")" ]]; then
    echo "::error::Expected the same annotated tag locally and on GitHub." >&2
    exit 1
fi
commit=$(gh api "repos/$GITHUB_REPOSITORY/git/tags/$object" | jq -er --arg tag "$tag" \
    'select(.tag == $tag and .verification.verified and .object.type == "commit") | .object.sha') || {
    echo "::error::GitHub must verify the signature of $tag and its target commit." >&2
    exit 1
}
if [[ ! "$commit" =~ ^[a-f0-9]{40}$ ]] || ! git merge-base --is-ancestor "$commit" "origin/$DEFAULT_BRANCH"; then
    echo "::error::The tag must point into the default branch's history." >&2
    exit 1
fi
printf '%s\n' "$commit"
