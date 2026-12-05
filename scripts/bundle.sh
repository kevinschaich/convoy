#!/bin/zsh
# Builds build/Convoy.app. Signs with the first "Apple Development" identity in the keychain, so
# macOS keeps the app's privacy permissions across rebuilds; falls back to ad-hoc signing.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
app=build/Convoy.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/convoy "$app/Contents/MacOS/Convoy"
mkdir -p "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Convoy</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>com.kevinschaich.Convoy</string>
    <key>CFBundleName</key><string>Convoy</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>Convoy finds and connects to your other Macs on this network.</string>
    <key>NSBonjourServices</key><array><string>_convoy._tcp</string></array>
</dict>
</plist>
PLIST

identity=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
codesign --force --sign "${identity:--}" --identifier com.kevinschaich.Convoy "$app"
echo "built $app (signed with ${identity:-an ad-hoc signature})"
