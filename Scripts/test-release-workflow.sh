#!/bin/bash
# Real Git and SSH signing with disposable local remotes and a fixture GitHub API.
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export PATH="$work:$PATH" RUNNER_TEMP="$work" DEFAULT_BRANCH=master GITHUB_REPOSITORY=fixture/source
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.org
export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.org

reject() {
    if "$@" >"$work/rejected.log" 2>&1; then
        echo "Unexpected success: $1" >&2
        exit 1
    fi
}

git init -q -b master source
git -C source commit -qm seed --allow-empty
git clone -q --bare source source.git
git clone -q --bare source tap.git
git clone -q tap.git tap
cd source
git remote add origin "$work/source.git"
git fetch -q origin
ssh-keygen -q -t ed25519 -N '' -f "$work/signing"
printf 'fixture@example.org %s\n' "$(cat "$work/signing.pub")" > "$work/signers"

cat > "$work/gh" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "$*" in
    "auth status "*) exit 0 ;;
    "api "*"/git/ref/tags/"*) git rev-parse "refs/tags/$TAG" ;;
    "api "*"/git/tags/"*)
        jq -n --arg tag "$TAG" --arg commit "$(git rev-parse HEAD)" --argjson verified "${VERIFIED:-true}" \
            '{tag:$tag,verification:{verified:$verified},object:{type:"commit",sha:$commit}}' ;;
    "api "*"/releases?"*) if [[ -n "${STABLE:-}" ]]; then echo "$STABLE"; fi ;;
    "release view "*"--json databaseId --jq .databaseId") echo 42 ;;
    "api "*"/releases/42") cat "$RUNNER_TEMP/draft" ;;
    "api "*"/actions/workflows/"*) echo '{"state":"active"}' ;;
    "api "*"/actions/variables?"*) echo "${MODE:-adhoc}" ;;
    "api "*"/actions/secrets?"*)
        if [[ "${API_FAILURE:-}" == 1 ]]; then exit 1; fi
        printf '%s\n' "${TAP_SECRET:-HOMEBREW_TAP_TOKEN}" "${UPDATE_SECRET:-TRAYNOOK_UPDATE_PRIVATE_KEY}" ;;
    "api repos/TrayNook/traynook"|"api repos/TrayNook/homebrew-tap") echo '{"private":false,"default_branch":"master"}' ;;
    *) echo "Unexpected gh call: $*" >&2; exit 1 ;;
esac
MOCK
chmod +x "$work/gh"
export TRAYNOOK_TAG_KEY_FILE="$work/signing" GITHUB_STEP_SUMMARY="$work/summary"
"$scripts/check-release-setup.sh"
TAP_SECRET=absent reject "$scripts/check-release-setup.sh"
UPDATE_SECRET=absent reject "$scripts/check-release-setup.sh"
MODE=notarized reject "$scripts/check-release-setup.sh"
API_FAILURE=1 reject "$scripts/check-release-setup.sh"
reject "$scripts/create-release-tag.sh" vnope
touch untracked
reject "$scripts/create-release-tag.sh" v1.10.0
mv untracked "$work/"
git commit -qm unpushed --allow-empty
reject "$scripts/create-release-tag.sh" v1.10.0
git checkout -q --detach origin/master

commit=$(git rev-parse HEAD)
for TAG in v1.10.0 v2.0.0-rc.1; do
    export TAG
    "$scripts/create-release-tag.sh" "$TAG"
    git -c gpg.ssh.allowedSignersFile="$work/signers" verify-tag "$TAG"
    [[ "$(git --git-dir="$work/source.git" rev-parse "$TAG")" == "$(git rev-parse "$TAG")" ]]
    reject "$scripts/create-release-tag.sh" "$TAG"
    VERIFIED=false reject "$scripts/verify-release-tag.sh" "$TAG"
    [[ "$("$scripts/verify-release-tag.sh" "$TAG")" == "$commit" ]]

    name="TrayNook-${TAG#v}.zip"
    manifest=$(jq -cn --arg name "$name" --arg tag "$TAG" '
        {($name):"sha256:zip", ($name + ".sha256"):"sha256:checksum"}
        + if $tag | contains("-") then {} else {"appcast.xml":"sha256:feed"} end')
    jq -n --arg tag "$TAG" --argjson manifest "$manifest" '
        {tag_name:$tag,draft:true,prerelease:($tag|contains("-")),
         assets:($manifest|to_entries|map({name:.key,digest:.value,state:"uploaded"}))}' > "$work/draft"
    verify=("$scripts/verify-release-draft.sh" "$TAG" "$commit")
    reject "${verify[@]}" '{"extra":"sha256:zip"}'
    reject "${verify[@]}" "$(jq -c --arg name "$name" '.[$name]="sha256:changed"' <<< "$manifest")"
    reject "$scripts/verify-release-draft.sh" "$TAG" wrong-commit "$manifest"
    STABLE=v1.9.0 "${verify[@]}" "$manifest"
    if [[ "$TAG" == *-* ]]; then
        tail -1 "$work/summary" | grep -q 'pre-release'
    else
        tail -1 "$work/summary" | grep -q 'new stable release'
        STABLE=v1.11.0 "${verify[@]}" "$manifest"
        tail -1 "$work/summary" | grep -q 'unchecked'
    fi
    jq '.draft=false' "$work/draft" > "$work/published"
    mv "$work/published" "$work/draft"
    reject "${verify[@]}" "$manifest"
done

cd "$work"
stage() {
    local version=$1 archive="$work/generated/release/TrayNook-$1.zip"
    mkdir -p generated/release
    printf '%s\n' "${2:-$version}" > "$archive"
    (cd generated/release && shasum -a 256 "${archive##*/}" > "$archive.sha256")
    python3 "$scripts/homebrew-cask.py" --version "$version" --archive "$archive" \
        --checksum "$archive.sha256" --casks "generated/cask"
}
sync_tap() {
    "$scripts/sync-homebrew-tap.sh" "$1" generated tap
}
for version in 1.0.0-alpha.1 1.9.0 1.10.0 2.0.0-beta.1 2.0.0-rc.1 1.0.0; do
    stage "$version"
    sync_tap "$version"
    if [[ "$version" == 1.0.0-alpha.1 ]]; then [[ ! -e tap/Casks/traynook.rb ]]; fi
    git --git-dir=tap.git cat-file -e "master:Casks/traynook@$version.rb"
done
[[ "$(git --git-dir=tap.git ls-tree master:Casks | wc -l)" -eq 7 ]]
git --git-dir=tap.git show master:Casks/traynook.rb | grep -q 'version "1.10.0"'
previous=$(git --git-dir=tap.git rev-parse master)
sync_tap 1.0.0
mv generated/cask generated/original
stage 1.0.0 changed
reject sync_tap 1.0.0
grep -q 'Refusing to change an existing versioned cask' "$work/rejected.log"
[[ "$previous" == "$(git --git-dir=tap.git rev-parse master)" ]]

# A failed Swift step must keep its exit code and expose useful Actions annotations.
mkdir "$work/Scripts"
cp "$scripts/test.sh" "$work/Scripts/"
cat > "$work/swift" <<'MOCK'
#!/bin/bash
echo 'Test "Release" recorded an issue at Release.swift:10:2: Expected 100% success.' >&2
echo 'App.swift:20:3: error: fixture compile failure' >&2
exit 9
MOCK
chmod +x "$work/swift"
status=0
GITHUB_ACTIONS=true "$work/Scripts/test.sh" > "$work/annotations" || status=$?
[[ $status == 9 ]]
grep -q '^::error::Test .*100%25 success' "$work/annotations"
grep -q '^::error::App.swift:20:3: error: fixture compile failure' "$work/annotations"
echo "Release checks passed for SSH tags, reviewed drafts, setup, stable ordering, prereleases, retries, and immutable history."
