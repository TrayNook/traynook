#!/bin/bash
set -euo pipefail

# Requires a macOS GUI session. Only --windows-only runs without Accessibility.
# Briefly opens a disposable menu; it never moves or clicks the pointer.
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --compile-only && "$1" != --windows-only ) ]]; then
  echo "Usage: Scripts/test-native-menu.sh [--compile-only | --windows-only]" >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/traynook-menu-check.XXXXXX")"
trap 'rm -rf "$check_dir"' EXIT

python3 - "$repo_dir/Sources/TrayNook/NativeMenuInteraction.swift" "$check_dir/WithoutMenuNotifications.swift" <<'PY'
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
before = '        interaction.receive(element, notification: notification)\n'
after = '        _ = (interaction, element, notification) // Suppress only AX callback delivery in this temporary check.\n'
if source.count(before) != 1:
    raise SystemExit('Menu observer changed; review the exact notification-suppression seam.')
Path(sys.argv[2]).write_text(source.replace(before, after))
PY

export CLANG_MODULE_CACHE_PATH="$check_dir/modules"
swiftc -swift-version 6 -parse-as-library -whole-module-optimization \
  -emit-object -emit-module -module-name InventoryIdentityCore \
  -emit-module-path "$check_dir/InventoryIdentityCore.swiftmodule" \
  "$repo_dir"/Prototypes/InventoryIdentitySpike/Sources/InventoryIdentityCore/*.swift \
  -o "$check_dir/InventoryIdentityCore.o"

for variant in NativeMenuInteraction WithoutMenuNotifications; do
  source="$repo_dir/Sources/TrayNook/NativeMenuInteraction.swift"
  if [[ "$variant" == WithoutMenuNotifications ]]; then
    source="$check_dir/WithoutMenuNotifications.swift"
  fi
  swiftc -swift-version 6 -parse-as-library -I "$check_dir" \
    "$check_dir/InventoryIdentityCore.o" "$source" \
    "$repo_dir/Sources/TrayNook/WindowMetadataReader.swift" \
    "$repo_dir/Tests/Manual/NativeMenuInteractionCheck.swift" \
    -o "$check_dir/$variant"
  if [[ "${1:-}" == --windows-only ]]; then
    echo "Checking native menu dismissal using only WindowServer"
    "$check_dir/$variant" "$check_dir/$variant-start" --windows-only
    exit 0
  fi
done
if [[ "${1:-}" == --compile-only ]]; then exit 0; fi

for variant in NativeMenuInteraction WithoutMenuNotifications; do
  echo "Checking $variant"
  "$check_dir/$variant" "$check_dir/$variant-start"
done
