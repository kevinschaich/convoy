#!/bin/zsh
# Builds the app and installs it in /Applications on this Mac and on any Macs named as arguments
# (ssh destinations, e.g. scripts/install.sh you@other-mac.local). A running copy on this Mac is quit
# and started again; a running copy on another Mac restarts itself into the new version.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/bundle.sh
# By identifier, not process name: Dock shortcuts are copies of Convoy with identifiers of their own.
running() { [[ $(osascript -e 'application id "com.kevinschaich.Convoy" is running' 2>/dev/null) == true ]]; }
was_running=false
if running; then
    was_running=true
    osascript -e 'tell application id "com.kevinschaich.Convoy" to quit' 2>/dev/null || true
    # Replace and reopen it only once it has gone: opening it while it is still quitting fails (-600).
    for _ in {1..100}; do running || break; sleep 0.1; done
fi
rm -rf /Applications/Convoy.app
cp -R build/Convoy.app /Applications/Convoy.app
echo "installed /Applications/Convoy.app"
# Started again in the background, so its MCP server is back for agents and nothing takes focus.
if $was_running; then
    open -g -a /Applications/Convoy.app && echo "started it again"
fi

for destination in "$@"; do
    rsync -a --delete build/Convoy.app "$destination":/Applications/
    # A running copy starts the new version itself and exits, with nothing opening on that Mac's screen.
    ssh "$destination" 'pkill -USR2 -x Convoy' || true
    echo "installed on $destination"
done
