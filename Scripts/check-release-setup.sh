#!/bin/bash
# Read-only check for the Release button. Inspect secret names, never values.
set -euo pipefail

repo=TrayNook/traynook
tap=TrayNook/homebrew-tap
check_mode=${1:---full}
case "$check_mode" in
    --full|--draft-guards|--publish-guards) ;;
    *) echo "Usage: $0 [--draft-guards|--publish-guards]" >&2; exit 2 ;;
esac
if [[ "$check_mode" == --full ]] && ! gh auth status --hostname github.com >/dev/null 2>&1; then
    echo "Sign in to GitHub CLI with access to $repo environment settings first." >&2
    exit 1
fi

failed=0
missing() {
    echo "Missing or inaccessible: $*" >&2
    failed=1
}
if [[ "$check_mode" == --full ]]; then
    for project in "$repo" "$tap"; do
        gh api "repos/$project" | jq -e '.private == false and .default_branch == "master"' >/dev/null ||
            missing "$project public repository with master as default"
    done
    for workflow in "$repo/actions/workflows/ci.yaml" "$repo/actions/workflows/release.yaml" \
            "$repo/actions/workflows/homebrew-tap.yaml" "$tap/actions/workflows/ci.yaml"; do
        gh api "repos/$workflow" | jq -e '.state == "active"' >/dev/null || missing "$workflow"
    done
    variables=$(gh api --paginate "repos/$repo/actions/variables?per_page=100" --jq '.variables[].name')
fi

environments=$(gh api --paginate "repos/$repo/environments?per_page=100" --jq '.environments[]')
for environment in release-tag release release-publish homebrew; do
    if [[ "$check_mode" == --draft-guards && "$environment" == release-publish ]]; then break; fi
    settings=$(jq -c --arg name "$environment" 'select(.name == $name)' <<< "$environments")
    if [[ -z "$settings" ]]; then
        missing "$environment environment"
        continue
    fi
    path="repos/$repo/environments/$environment"
    if jq -e '.deployment_branch_policy.custom_branch_policies' <<< "$settings" >/dev/null; then
        refs=$(gh api --paginate "$path/deployment-branch-policies?per_page=100" \
            --jq '.branch_policies[] | .type + ":" + .name' | LC_ALL=C sort)
        expected='branch:master'
        if [[ "$environment" != release-publish ]]; then expected+=$'\ntag:v*'; fi
        [[ "$refs" == "$expected" ]] || missing "$environment exact deployment branch/tag rules"
    else
        missing "$environment selected deployment branches and tags"
    fi
    if [[ "$environment" == release-publish || "$environment" == release ]]; then
        jq -e 'any(.protection_rules[]; .type == "required_reviewers" and (.reviewers | length > 0))' \
            <<< "$settings" >/dev/null || missing "$environment required reviewer"
    fi
    if [[ "$check_mode" != --full || "$environment" == release-publish ]]; then continue; fi
    secrets=$(gh api --paginate "$path/secrets?per_page=100" --jq '.secrets[].name')
    variable=''
    case "$environment" in
        release-tag)
            variable=TRAYNOOK_TAG_EMAIL
            required=(TRAYNOOK_TAG_SIGNING_KEY)
            ;;
        release)
            variable=TRAYNOOK_UPDATE_PUBLIC_KEY
            required=(TRAYNOOK_UPDATE_PRIVATE_KEY)
            mode=$(gh api "$path/variables?per_page=100" --paginate \
                --jq '.variables[] | select(.name == "TRAYNOOK_DISTRIBUTION") | .value')
            if [[ -z "$mode" ]] && grep -Fxq TRAYNOOK_DISTRIBUTION <<< "$variables"; then
                mode=$(gh api "repos/$repo/actions/variables/TRAYNOOK_DISTRIBUTION" --jq .value)
            fi
            case "${mode:-adhoc}" in
                adhoc) ;;
                notarized)
                    required+=(DEVELOPER_ID_CERTIFICATE_BASE64 DEVELOPER_ID_CERTIFICATE_PASSWORD
                        APP_STORE_CONNECT_API_KEY_BASE64 APP_STORE_CONNECT_KEY_ID APP_STORE_CONNECT_ISSUER_ID)
                    ;;
                *) missing "valid TRAYNOOK_DISTRIBUTION (adhoc or notarized)" ;;
            esac
            ;;
        homebrew)
            if grep -Fxq HOMEBREW_TAP_DEPLOY_KEY <<< "$secrets"; then continue; fi
            required=(HOMEBREW_TAP_TOKEN)
            ;;
    esac
    for secret in "${required[@]}"; do
        grep -Fxq "$secret" <<< "$secrets" || missing "$environment secret $secret"
    done
    if [[ -n "$variable" ]] && ! grep -Fxq "$variable" <<< "$variables"; then
        gh api --paginate "$path/variables?per_page=100" --jq '.variables[].name' |
            grep -Fx "$variable" >/dev/null || missing "$environment variable $variable"
    fi
done
if [[ "$check_mode" != --full ]]; then
    # Distinguish incomplete setup from API failures for a tag pushed before setup.
    if (( failed )); then exit 3; fi
    echo "Release environment protections found."
    exit 0
fi
if (( failed )); then exit 1; fi
echo "Release configuration names and protections found. Verify signing identities and push access with a release rehearsal."
