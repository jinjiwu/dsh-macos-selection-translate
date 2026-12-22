#!/bin/bash
# 编译并安装 DSH 划词翻译的 macOS 助手 App（原生 NSPanel 图标 + 翻译窗口），
# 并注册 LaunchAgent 让它随登录启动。
#
# 用法：bash macos/build-app.sh [--no-launch]

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/.build"
APP_NAME="DSHSelectionTranslate"
INSTALL_DIR="$HOME/Library/Application Support/DSH/SelectionTranslate"
APP="$INSTALL_DIR/$APP_NAME.app"
AGENT="$HOME/Library/LaunchAgents/local.dsh.selection-translate.plist"
BUNDLE_ID="local.dsh.selection-translate.helper"
LAUNCH=1

[ "${1:-}" = "--no-launch" ] && LAUNCH=0

rm -rf "$BUILD"
mkdir -p "$BUILD"

echo "== 编译 Swift =="
case "$(uname -m)" in
  arm64) SWIFT_TARGET="arm64-apple-macosx13.0" ;;
  *) SWIFT_TARGET="x86_64-apple-macosx13.0" ;;
esac
/usr/bin/swiftc -O -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -framework Cocoa -framework ApplicationServices -framework AVFoundation \
  -o "$BUILD/$APP_NAME" "$ROOT/app/main.swift"

echo "== 组装 App bundle =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleExecutable</key>
	<string>$APP_NAME</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleName</key>
	<string>DSH 划词翻译</string>
	<key>CFBundleDisplayName</key>
	<string>DSH 划词翻译</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Local helper for DeepSeek Harness</string>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$APP/Contents/Info.plist" >/dev/null
/usr/bin/codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "== 清理旧的 LaunchAgent（生命周期现在归 DSH 插件管） =="
/bin/launchctl bootout "gui/$(id -u)/local.dsh.selection-translate" >/dev/null 2>&1 || true
rm -f "$HOME/Library/LaunchAgents/local.dsh.selection-translate.plist"

echo "已安装：$APP"
echo "助手由 DSH 插件在启用时启动、停用时退出。"
echo "首次使用需在 系统设置 → 隐私与安全性 → 辅助功能 中勾选「DSH 划词翻译」。"
