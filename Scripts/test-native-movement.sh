#!/bin/bash
set -euo pipefail

# Live macOS GUI check. Requires Accessibility for the invoking terminal.
# Moves/clicks only a disposable fixture; keep the pointer and keyboard idle.
# Prefix with Scripts/with-traynook-closed.swift to keep fixtures out of Dev's saved layout.
# --pointer-motion checks AXPress while mouse-motion events remain active.
# It posts moves at the current position, without displacing the pointer.
# --reorder reverses/restores a disposable pair and checks cancellation with a hidden sentinel witness.
# --relaunch-pair verifies stable identity when one app recreates two status items in the opposite order.
# --layout layout.json lets --reorder and --clipped temporarily conceal saved hidden items on a crowded bar.
# --compile-only verifies the harness without launching it or posting input.
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/traynook-movement-check.XXXXXX")"
token=${check_dir##*.}
trap 'rm -rf "$check_dir"' EXIT
source "$repo_dir/Scripts/native-check.sh"
build_controller_check "$repo_dir/Sources/TrayNook/NativeMenuBarController.swift" \
  "$repo_dir/Sources/TrayNook/LayoutStore.swift" \
  "$repo_dir/Sources/TrayNook/NativeMenuInteraction.swift" \
  "$repo_dir/Tests/Manual/FixtureInventory.swift" \
  "$repo_dir/Tests/Manual/NativeMovementCheck.swift" \
  -o "$check_dir/NativeMovementCheck"

if [[ "${1:-}" == --compile-only ]]; then exit 0; fi

for role in Harness Fixture; do
  package_check "$role" NativeMovementCheck "NativeCheck.$role.$token" "TrayNook $role Check"
done

"$check_dir/Harness.app/Contents/MacOS/NativeMovementCheck" "$check_dir" "$@"
