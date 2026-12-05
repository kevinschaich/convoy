#!/bin/zsh
# Redraws the app icon from scripts/make-icon.swift into Resources/AppIcon.icns.
set -euo pipefail
cd "$(dirname "$0")/.."

iconset=$(mktemp -d)/AppIcon.iconset
swift scripts/make-icon.swift "$iconset"
iconutil -c icns "$iconset" -o Resources/AppIcon.icns
echo "wrote Resources/AppIcon.icns"
