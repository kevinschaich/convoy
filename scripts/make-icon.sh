#!/bin/zsh
# Redraws the app icon from scripts/make-icon.swift into Resources/AppIcon.icns for the Mac and into the
# iPhone and iPad app's asset catalog.
set -euo pipefail
cd "$(dirname "$0")/.."

iconset=$(mktemp -d)/AppIcon.iconset
catalog=Sources/ConvoyMobile/Assets.xcassets
mkdir -p $catalog
print -r -- '{ "info" : { "author" : "xcode", "version" : 1 } }' > $catalog/Contents.json
swift scripts/make-icon.swift "$iconset" $catalog/AppIcon.appiconset
iconutil -c icns "$iconset" -o Resources/AppIcon.icns
echo "wrote Resources/AppIcon.icns and $catalog"
