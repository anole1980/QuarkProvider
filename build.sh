#!/bin/bash
# 构建 QuarkPan.app（宿主 + FileProvider 扩展 + QuickLook 预览扩展），ad-hoc 签名
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD="$ROOT/build"
APP="$BUILD/QuarkPan.app"
APPEX="$APP/Contents/PlugIns/QuarkPanFileProvider.appex"
APPEXQL="$APP/Contents/PlugIns/QuarkPanQuickLook.appex"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APPEX/Contents/MacOS" "$APPEXQL/Contents/MacOS"

echo "== 编译宿主 App =="
swiftc -O -swift-version 5 \
  "$ROOT/sources/Shared/QuarkClient.swift" \
  "$ROOT/sources/Shared/SharedConfig.swift" \
  "$ROOT/sources/Shared/AccountStore.swift" \
  "$ROOT/sources/Shared/ProviderSettings.swift" \
  "$ROOT/sources/Shared/QuarkTVClient.swift" \
  "$ROOT/sources/Shared/CancelIPC.swift" \
  "$ROOT/sources/Host/SettingsUI.swift" \
  "$ROOT/sources/Host/StreamSessionClient.swift" \
  "$ROOT/sources/Host/main.swift" \
  -o "$APP/Contents/MacOS/QuarkPan"

echo "== 编译 FileProvider 扩展 =="
swiftc -O -swift-version 5 -parse-as-library \
  "$ROOT/sources/Shared/QuarkClient.swift" \
  "$ROOT/sources/Shared/SharedConfig.swift" \
  "$ROOT/sources/Shared/AccountStore.swift" \
  "$ROOT/sources/Shared/ProviderSettings.swift" \
  "$ROOT/sources/Shared/QuarkTVClient.swift" \
  "$ROOT/sources/Shared/CancelIPC.swift" \
  "$ROOT/sources/Extension/QuarkItem.swift" \
  "$ROOT/sources/Extension/QuarkEnumerator.swift" \
  "$ROOT/sources/Extension/FileProviderExtension.swift" \
  -Xlinker -e -Xlinker _NSExtensionMain -lextension \
  -o "$APPEX/Contents/MacOS/QuarkPanFileProvider"

echo "== 编译 QuickLook 预览扩展 =="
swiftc -O -swift-version 5 -parse-as-library \
  "$ROOT/sources/Shared/AccountStore.swift" \
  "$ROOT/sources/Shared/QuarkTVClient.swift" \
  "$ROOT/sources/QuickLook/QuickLookExtension.swift" \
  -Xlinker -e -Xlinker _NSExtensionMain -lextension \
  -o "$APPEXQL/Contents/MacOS/QuarkPanQuickLook"

cp "$ROOT/sources/Host/Info.plist" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp -R "$ROOT/sources/Host/zh-Hans.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
if [ -f "$ROOT/sources/Host/AppIcon.icns" ]; then
  mkdir -p "$APP/Contents/Resources"
  cp "$ROOT/sources/Host/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  plutil -insert CFBundleIconFile -string AppIcon "$APP/Contents/Info.plist" 2>/dev/null || plutil -replace CFBundleIconFile -string AppIcon "$APP/Contents/Info.plist"
fi
cp "$ROOT/sources/Extension/Info.plist" "$APPEX/Contents/Info.plist"
cp "$ROOT/sources/QuickLook/Info.plist" "$APPEXQL/Contents/Info.plist"

echo "== 图标 =="
if [ -f "$ROOT/build/AppIcon.icns" ]; then
  mkdir -p "$APP/Contents/Resources" "$APPEX/Contents/Resources" "$APPEXQL/Contents/Resources"
  cp "$ROOT/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  cp "$ROOT/build/AppIcon.icns" "$APPEX/Contents/Resources/AppIcon.icns"
  cp "$ROOT/build/AppIcon.icns" "$APPEXQL/Contents/Resources/AppIcon.icns"
  plutil -replace CFBundleIconFile -string AppIcon "$APP/Contents/Info.plist"
  plutil -replace CFBundleIconFile -string AppIcon "$APPEX/Contents/Info.plist"
  plutil -replace CFBundleIconFile -string AppIcon "$APPEXQL/Contents/Info.plist"
else
  echo "（缺少 build/AppIcon.icns，跳过图标）"
fi

echo "== 签名 =="
codesign --force --sign - --timestamp=none \
  --entitlements "$ROOT/entitlements/quicklook.plist" \
  "$APPEXQL" >/dev/null 2>&1 || codesign --force --sign - --entitlements "$ROOT/entitlements/quicklook.plist" "$APPEXQL"
codesign --force --sign - --timestamp=none \
  --entitlements "$ROOT/entitlements/extension.plist" \
  "$APPEX" >/dev/null 2>&1 || codesign --force --sign - --entitlements "$ROOT/entitlements/extension.plist" "$APPEX"
codesign --force --sign - --timestamp=none \
  --entitlements "$ROOT/entitlements/host.plist" \
  "$APP" >/dev/null 2>&1 || codesign --force --sign - --entitlements "$ROOT/entitlements/host.plist" "$APP"

echo "✅ 构建完成: $APP"
