# Shared by the disposable macOS fixture checks. Each script owns its check_dir.
build_check_core() {
  export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$repo_dir/.build/ModuleCache}"
  mkdir -p "$CLANG_MODULE_CACHE_PATH"
  swiftc -swift-version 6 -parse-as-library -whole-module-optimization \
    -emit-object -emit-module -module-name InventoryIdentityCore \
    -emit-module-path "$check_dir/InventoryIdentityCore.swiftmodule" \
    "$repo_dir"/Sources/InventoryIdentityCore/*.swift -o "$check_dir/InventoryIdentityCore.o"
}

build_controller_check() {
  local controller=$1
  shift
  build_check_core
  swiftc -swift-version 6 -parse-as-library -I "$check_dir" \
    "$check_dir/InventoryIdentityCore.o" "$controller" \
    "$repo_dir/Sources/TrayNook/NativeMenuInteraction.swift" \
    "$repo_dir/Sources/TrayNook/WindowMetadataReader.swift" \
    "$repo_dir/Sources/TrayNook/DiagnosticHistory.swift" "$@"
}

package_check() {
  local app_dir="$check_dir/$1.app" executable=$2 identifier=$3 name=${4:-}
  mkdir -p "$app_dir/Contents/MacOS"
  cp "$check_dir/$executable" "$app_dir/Contents/MacOS/$executable"
  cat > "$app_dir/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$executable</string>
<key>CFBundleIdentifier</key><string>io.github.mahenzon.TrayNook.$identifier</string>
${name:+<key>CFBundleName</key><string>$name</string>}
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
EOF
  codesign --force --sign - "$app_dir" >/dev/null
}
