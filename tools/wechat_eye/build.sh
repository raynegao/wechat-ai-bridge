#!/bin/bash
# 编译 WeChatEye.app 并用 Apple Development 证书签名（签名稳定 → 屏幕录制授权在重编译后仍有效）
set -euo pipefail
cd "$(dirname "$0")"
APP=WeChatEye.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library -o "$APP/Contents/MacOS/WeChatEye" main.swift
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.rayne.wechateye</string>
  <key>CFBundleName</key><string>WeChatEye</string>
  <key>CFBundleExecutable</key><string>WeChatEye</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
IDENT="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/{print $2; exit}')"
codesign --force --sign "${IDENT:--}" "$APP"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|Authority=Apple Development|Signature=adhoc" || true
echo "built $(pwd)/$APP"
