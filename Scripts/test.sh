#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
export CLANG_MODULE_CACHE_PATH="$root/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$root/.build/cache" "$root/.build/config" "$root/.build/security"
tests=(swift test --package-path "$root" --disable-sandbox --cache-path "$root/.build/cache"
    --config-path "$root/.build/config" --security-path "$root/.build/security" "$@")
if [[ "${GITHUB_ACTIONS:-}" != true ]]; then exec "${tests[@]}"; fi

# Expose Swift failures in the check summary even when job logs require sign-in.
# Keep pipefail so a successful formatter cannot hide a failed test command.
"${tests[@]}" 2>&1 | awk '
    { print }
    /recorded an issue|(^|: )error: / && count++ < 10 {
        gsub(/%/, "%25")
        gsub(/\r/, "%0D")
        print "::error::" substr($0, 1, 1200)
    }
'
