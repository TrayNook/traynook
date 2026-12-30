#!/bin/bash
set -euo pipefail

# Full production UI regression; requires macOS GUI and Accessibility for the
# invoking terminal. Prefix with Scripts/with-traynook-closed.swift and leave
# input idle. Opens only the disposable fixture's menu. Layout and preferences
# use unique test bundle IDs.
# --layout copies existing placements read-only, then adds a selected fixture
# and an independently monitored Always Hidden sentinel. Real hidden
# placements can move. Check all surviving original windows after cleanup.
# --require-still-pointer rejects sampled pointer displacement during either dropdown activation.
# Usage: Scripts/test-dropdown-ui.sh --compile-only
#        Scripts/test-dropdown-ui.sh [--layout layout.json] [--invalid-positions] [--require-still-pointer] [app]
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
app="$repo_dir/dist/TrayNook Dev.app"
compile_only=false
invalid=false
still_pointer=false
layout=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --compile-only) compile_only=true ;;
    --invalid-positions) invalid=true ;;
    --require-still-pointer) still_pointer=true ;;
    --layout)
      if [[ $# -lt 2 || ! -f "$2" ]]; then
        echo "--layout requires an existing JSON file." >&2
        exit 2
      fi
      layout=$2
      shift
      ;;
    --*) echo "Unknown option: $1" >&2; exit 2 ;;
    *) app=$1 ;;
  esac
  shift
done
if [[ "$compile_only" == false && ! -x "$app/Contents/MacOS/TrayNook" ]]; then
  echo "Build TrayNook first: Scripts/build-app.sh" >&2
  exit 2
fi
check_dir=$(mktemp -d "${TMPDIR:-/tmp}/traynook-dropdown-ui.XXXXXX")
token=$(uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]')
harness="$check_dir/Harness.app/Contents/MacOS/DropdownUIRegression"
cleanup() {
  if [[ -x "$harness" ]]; then "$harness" "$check_dir" "$token" --cleanup; fi
  rm -rf "$check_dir"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
source "$repo_dir/Scripts/native-check.sh"
build_check_core
swiftc -swift-version 6 -parse-as-library -I "$check_dir" "$check_dir/InventoryIdentityCore.o" \
  "$repo_dir/Tests/InventoryIdentityCoreTests/Support/DropdownPreflight.swift" \
  "$repo_dir/Tests/Manual/DropdownUIRegression.swift" -o "$check_dir/DropdownUIRegression"
if [[ "$compile_only" == true ]]; then exit 0; fi
for role in Harness Fixture Sentinel; do
  package_check "$role" DropdownUIRegression "UIRegression.$role.$token" "TrayNook UI $role"
done
ditto "$app" "$check_dir/App.app"
plutil -replace CFBundleIdentifier -string "io.github.mahenzon.TrayNook.UIRegression.App.$token" "$check_dir/App.app/Contents/Info.plist"
codesign --force --sign - "$check_dir/App.app" >/dev/null
codesign --verify --deep --strict "$check_dir/App.app"
printf 'Testing packaged TrayNook build %s\n' "$(plutil -extract CFBundleVersion raw "$check_dir/App.app/Contents/Info.plist")"
set -- "$check_dir" "$token"
if [[ "$invalid" == true ]]; then set -- "$@" --invalid-positions; fi
if [[ "$still_pointer" == true ]]; then set -- "$@" --require-still-pointer; fi
if [[ -n "$layout" ]]; then set -- "$@" --layout "$layout"; fi
"$harness" "$@"
