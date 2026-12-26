#!/bin/bash
set -euo pipefail
# Live GUI check. Prefix with Scripts/with-traynook-closed.swift and keep input idle.
# Only owned fixtures move.
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --compile-only ) ]]; then
  echo "Usage: Scripts/test-native-placement.sh [--compile-only]" >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/traynook-placement-check.XXXXXX")"
trap 'rm -rf "$check_dir"' EXIT
source "$repo_dir/Scripts/native-check.sh"
build_controller_check "$repo_dir/Sources/TrayNook/NativeMenuBarController.swift" \
  "$repo_dir/Tests/Manual/FixtureInventory.swift" \
  "$repo_dir/Tests/TrayNookTests/FixtureVisibility.swift" \
  "$repo_dir/Tests/Manual/SelectivePlacementCheck.swift" -o "$check_dir/Check"
if [[ "${1:-}" == --compile-only ]]; then exit 0; fi
token="$(uuidgen)"
for role in Harness Source Sentinel Anchor; do
  package_check "$role" Check "PlacementCheck.$role.$token" "TrayNook Placement $role"
done
"$check_dir/Harness.app/Contents/MacOS/Check" "$check_dir" "$token" Harness
