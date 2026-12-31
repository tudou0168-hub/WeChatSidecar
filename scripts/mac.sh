#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.0
if [[ -d "$PWD/.cache/cargo/registry" ]];then export CARGO_HOME="$PWD/.cache/cargo"; fi
npm run build
(cd src-tauri && cargo build --locked --release)
app="${OUTPUT_DIR:-$PWD/out}/会话助手.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks}
cp src-tauri/target/release/wechat-sidecar "$app/Contents/MacOS/"
cp src-tauri/target/release/libChatCapture.dylib "$app/Contents/Frameworks/"
cp src-tauri/icons/app.icns "$app/Contents/Resources/"
cp src/upstream/agent/LICENSE "$app/Contents/Resources/Agent-WeChat-LICENSE"
cp src/upstream/wxhelper/LICENSE "$app/Contents/Resources/wxhelper-LICENSE"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDisplayName</key><string>会话助手</string>
<key>CFBundleName</key><string>会话助手</string>
<key>CFBundleIdentifier</key><string>local.sidecar.chatdesk</string>
<key>CFBundleExecutable</key><string>wechat-sidecar</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleIconFile</key><string>app</string>
<key>NSScreenCaptureUsageDescription</key><string>仅识别前台微信窗口的聊天标题和可见文字。文字和画面仅在本机内存处理。</string>
</dict></plist>
PLIST
codesign --force --sign - "$app/Contents/Frameworks/libChatCapture.dylib"
# Stable designated requirement so Screen Recording / Accessibility grants survive rebuilds.
codesign --force --sign - --identifier "local.sidecar.chatdesk" --requirements '=designated => identifier "local.sidecar.chatdesk"' "$app"
codesign --verify --deep --strict "$app"
echo "$app"
