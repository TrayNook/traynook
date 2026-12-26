#!/bin/bash
# Optional maintainer check. Only secret names are accessible through the API.
set -euo pipefail

repo=TrayNook/traynook
tap=TrayNook/homebrew-tap
for project in "$repo" "$tap"; do
    gh api "repos/$project" | jq -e '.private == false and .default_branch == "master"' >/dev/null || {
        echo "Expected public $project with master as default." >&2
        exit 1
    }
done
for workflow in "$repo/actions/workflows/ci.yaml" "$repo/actions/workflows/release.yaml" \
        "$repo/actions/workflows/homebrew-tap.yaml" "$tap/actions/workflows/ci.yaml"; do
    gh api "repos/$workflow" | jq -e '.state == "active"' >/dev/null || {
        echo "Missing or inactive workflow: $workflow" >&2
        exit 1
    }
done

secrets=$(gh api --paginate "repos/$repo/actions/secrets?per_page=100" --jq '.secrets[].name')
mode=$(gh api --paginate "repos/$repo/actions/variables?per_page=100" \
    --jq '.variables[] | select(.name == "TRAYNOOK_DISTRIBUTION") | .value')
required=(TRAYNOOK_UPDATE_PRIVATE_KEY HOMEBREW_TAP_TOKEN)
case "${mode:-adhoc}" in
    adhoc) ;;
    notarized)
        required+=(DEVELOPER_ID_CERTIFICATE_BASE64 DEVELOPER_ID_CERTIFICATE_PASSWORD
            APP_STORE_CONNECT_API_KEY_BASE64 APP_STORE_CONNECT_KEY_ID APP_STORE_CONNECT_ISSUER_ID) ;;
    *) echo "Invalid TRAYNOOK_DISTRIBUTION." >&2; exit 1 ;;
esac
missing=0
for name in "${required[@]}"; do
    if ! grep -Fxq "$name" <<< "$secrets"; then
        echo "Missing repository secret in $repo: $name" >&2
        missing=1
    fi
done
if (( missing )); then exit 1; fi
echo "Found release workflows and repository secret names. A release verifies their values and tap access."
