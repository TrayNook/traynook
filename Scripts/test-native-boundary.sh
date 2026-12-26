#!/bin/bash
set -euo pipefail
# GUI check of TrayNook-owned status items only; no Accessibility or input events.
# Prefix with Scripts/with-traynook-closed.swift to keep fixtures out of Dev's saved layout.
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --compile-only ) ]]; then
  echo "Usage: Scripts/test-native-boundary.sh [--compile-only]" >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/traynook-boundary-check.XXXXXX")"
trap 'rm -rf "$check_dir"' EXIT
source "$repo_dir/Scripts/native-check.sh"
build_controller_check "$repo_dir/Sources/TrayNook/NativeMenuBarController.swift" \
  "$repo_dir/Tests/Manual/BoundaryVisibilityCheck.swift" -o "$check_dir/Check"
app_dir="$check_dir/BoundaryCheck.app"
package_check BoundaryCheck Check "BoundaryCheck.$(uuidgen)"
if [[ "${1:-}" == --compile-only ]]; then exit 0; fi
log="$check_dir/result.log"
open -W -n --stdout "$log" --stderr "$log" "$app_dir"
cat "$log"
/usr/bin/grep -q '^BOUNDARY_VISIBILITY_CHECK_PASSED$' "$log"
