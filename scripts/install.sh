#!/bin/zsh
# Builds the app and installs it in /Applications on this Mac and on any Macs named as arguments
# (ssh destinations, e.g. scripts/install.sh you@other-mac.local). Quits a running copy on this Mac
# first; a running copy on another Mac restarts itself into the new version.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/bundle.sh
osascript -e 'tell application id "com.kevinschaich.Convoy" to quit' 2>/dev/null || true
rm -rf /Applications/Convoy.app
cp -R build/Convoy.app /Applications/Convoy.app
echo "installed /Applications/Convoy.app"

for destination in "$@"; do
    rsync -a --delete build/Convoy.app "$destination":/Applications/
    # A running copy starts the new version itself and exits, with nothing opening on that Mac's screen.
    ssh "$destination" 'pkill -USR2 -x Convoy' || true
    echo "installed on $destination"
done
