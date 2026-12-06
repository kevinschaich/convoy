#!/bin/zsh
# Builds build/Convoy.app and signs it with the hardened runtime, as notarization requires. The identity
# is CONVOY_SIGNING_IDENTITY if set, else the keychain's first "Developer ID Application" (for builds
# others download), else its first "Apple Development" (for this Mac's own), else an ad-hoc signature.
# A stable identity is what lets macOS keep the app's privacy permissions across updates.
# CONVOY_VERSION sets the version shown (default 0.1.0); the build number is the commit count.
set -euo pipefail
cd "$(dirname "$0")/.."
version=${CONVOY_VERSION:-0.1.0}
build=$(git rev-list --count HEAD 2>/dev/null || echo 1)

swift build -c release
app=build/Convoy.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/convoy "$app/Contents/MacOS/Convoy"
mkdir -p "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Convoy</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>com.kevinschaich.Convoy</string>
    <key>CFBundleName</key><string>Convoy</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$build</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>Convoy finds and connects to your other Macs on this network.</string>
    <key>NSAppleEventsUsageDescription</key><string>Convoy's Messages agent sends its replies with Messages.</string>
    <key>NSBonjourServices</key><array><string>_convoy._tcp</string></array>
</dict>
</plist>
PLIST

# The hardened runtime refuses to send Apple Events (the Messages agent's replies) without this.
entitlements=build/Convoy.entitlements
cat > "$entitlements" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.automation.apple-events</key><true/></dict></plist>
ENT

identities=$(security find-identity -v -p codesigning)
identity=${CONVOY_SIGNING_IDENTITY:-$(print -r -- "$identities" | awk -F'"' '/Developer ID Application/ {print $2; exit}')}
[[ -n $identity ]] || identity=$(print -r -- "$identities" | awk -F'"' '/Apple Development/ {print $2; exit}')
if [[ -z $identity ]]; then
    codesign --force --sign - --identifier com.kevinschaich.Convoy "$app"
else
    # A secure timestamp is required for notarization; it needs the network, so only for Developer ID.
    timestamp=$([[ $identity == "Developer ID Application"* ]] && print -- --timestamp || print -- --timestamp=none)
    codesign --force --options runtime --entitlements "$entitlements" $timestamp --sign "$identity" --identifier com.kevinschaich.Convoy "$app"
fi
echo "built $app $version ($build), signed with ${identity:-an ad-hoc signature}"
