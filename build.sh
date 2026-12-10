#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="CF VPS Admin.app"
APP_BUNDLE="$ROOT_DIR/$APP_NAME"
STAGE_DIR="/tmp/cfvpsadmin_stage_$$"
STAGE_BUNDLE="$STAGE_DIR/$APP_NAME"
CONTENTS_DIR="$STAGE_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

echo "==> 初始化离线暂存构建目录..."
rm -rf "$STAGE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> 生成 macOS 应用图标 (完整 Retina .iconset)..."
MODULE_CACHE="/tmp/cfvpsadmin_module_cache"
mkdir -p "$MODULE_CACHE"
ICON_GEN_BIN="/tmp/cfvpsadmin_icongen_$$"
swiftc -swift-version 6 -module-cache-path "$MODULE_CACHE" "$ROOT_DIR/macos-app/generate_icon.swift" -o "$ICON_GEN_BIN"
"$ICON_GEN_BIN" "$RESOURCES_DIR/AppIcon.icns"
rm -f "$ICON_GEN_BIN"

echo "==> 编译原生 macOS SwiftUI 可执行程序 (Swift 6)..."
swiftc \
  -O \
  -swift-version 6 \
  -parse-as-library \
  -module-cache-path "$MODULE_CACHE" \
  -target arm64-apple-macosx15.0 \
  "$ROOT_DIR/macos-app/Sources/Models.swift" \
  "$ROOT_DIR/macos-app/Sources/DependencyManager.swift" \
  "$ROOT_DIR/macos-app/Sources/TunnelLauncher.swift" \
  "$ROOT_DIR/macos-app/Sources/AdminViewModel.swift" \
  "$ROOT_DIR/macos-app/Sources/ServiceTokenSheet.swift" \
  "$ROOT_DIR/macos-app/Sources/DependencySheet.swift" \
  "$ROOT_DIR/macos-app/Sources/HostFormSheets.swift" \
  "$ROOT_DIR/macos-app/Sources/ContentView.swift" \
  "$ROOT_DIR/macos-app/Sources/CFVPSAdminApp.swift" \
  -o "$MACOS_DIR/CFVPSAdmin"

echo "==> 打包内置 Ansible Playbook 与实时回调插件..."
mkdir -p "$RESOURCES_DIR/ansible/callback_plugins"
cp "$ROOT_DIR/ansible/ansible.cfg" "$RESOURCES_DIR/ansible/"
cp "$ROOT_DIR/ansible/upgrade.yml" "$RESOURCES_DIR/ansible/"
cp "$ROOT_DIR/ansible/ping.yml" "$RESOURCES_DIR/ansible/"
cp "$ROOT_DIR/ansible/reboot.yml" "$RESOURCES_DIR/ansible/"
cp "$ROOT_DIR/ansible/switch_protocol.yml" "$RESOURCES_DIR/ansible/"
cp "$ROOT_DIR/ansible/callback_plugins/vps_stream.py" "$RESOURCES_DIR/ansible/callback_plugins/"

echo "==> 写入 Info.plist..."
BUILD_VERSION="$(date +%Y%m%d%H%M%S)"
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>CF VPS 管理面板</string>
    <key>CFBundleExecutable</key>
    <string>CFVPSAdmin</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.cfvpsadmin</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>CF VPS Admin</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>用于通过 macOS 终端或管理员授权安装缺失依赖。</string>
</dict>
</plist>
EOF

echo "==> 对应用包执行本地签名并原子替换..."
codesign --force --deep --sign - "$STAGE_BUNDLE"
rm -rf "$APP_BUNDLE"
mv "$STAGE_BUNDLE" "$APP_BUNDLE"

echo "==> 刷新 LaunchServices 与 Finder 图标缓存..."
touch "$APP_BUNDLE"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE"
/usr/bin/osascript -e "tell application \"Finder\" to update POSIX file \"$APP_BUNDLE\"" >/dev/null 2>&1 || true

echo "==> 构建成功: $APP_BUNDLE"
