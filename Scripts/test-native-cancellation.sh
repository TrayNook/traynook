#!/bin/bash
set -euo pipefail
# Live owned-fixture check. Prefix with Scripts/with-traynook-closed.swift and keep input idle.
# Instruments only a temporary copy: production has no test hooks or flags.
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/traynook-cancellation-check.XXXXXX")"
trap 'rm -rf "$check_dir"' EXIT
python3 - "$repo_dir/Sources/TrayNook/NativeMenuBarController.swift" "$check_dir/NativeMenuBarController.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
replacements = {
    '    marker.postToPid(pid)\n': '    marker.postToPid(pid)\n    SelectiveCancellationHooks.callback?(event.type, "queued")\n',
    '          relay.event.post(tap: .cgSessionEventTap)\n': '          SelectiveCancellationHooks.posted(relay.event.type)\n          relay.event.post(tap: .cgSessionEventTap)\n',
    '          relay.onDelivered?()\n': '          relay.onDelivered?()\n          SelectiveCancellationHooks.callback?(relay.event.type, "delivered")\n',
    '    guard let release = pendingRelease else { return }\n': '    guard let release = pendingRelease else { return }\n    SelectiveCancellationHooks.emergencyReleases += 1\n',
}
for before, after in replacements.items():
    if source.count(before) != 1:
        raise SystemExit('Controller changed; review the exact cancellation instrumentation seam.')
    source = source.replace(before, after)
source += '''
@MainActor enum SelectiveCancellationHooks {
  static var callback: ((CGEventType, String) -> Void)?
  static var downPosts = 0
  static var upPosts = 0
  static var emergencyReleases = 0
  static func posted(_ type: CGEventType) {
    if type == .leftMouseDown { downPosts += 1 }
    if type == .leftMouseUp { upPosts += 1 }
  }
  static func reset() { downPosts = 0; upPosts = 0; emergencyReleases = 0 }
}
'''
Path(sys.argv[2]).write_text(source)
PY
source "$repo_dir/Scripts/native-check.sh"
build_controller_check "$check_dir/NativeMenuBarController.swift" \
  "$repo_dir/Tests/Manual/FixtureInventory.swift" \
  "$repo_dir/Tests/TrayNookTests/FixtureVisibility.swift" \
  "$repo_dir/Tests/Manual/SelectiveCancellationCheck.swift" -o "$check_dir/Check"
for role in Harness Fixture Sentinel; do
  package_check "$role" Check "CancellationCheck.$role" "TrayNook Cancellation $role"
done
if [[ "${1:-}" == "--compile-only" ]]; then exit 0; fi
"$check_dir/Harness.app/Contents/MacOS/Check" "$check_dir"
