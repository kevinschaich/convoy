#!/bin/zsh
# Builds the iPhone and iPad app with Xcode's command-line tools (the Xcode app never opens) and installs
# it on every iPhone and iPad paired with this Mac that can be reached now, by cable or Wi-Fi. A device
# must be unlocked to install. Signing uses the team in ios/Convoy.xcodeproj and the account signed in to
# Xcode; a device that is new to the team is registered with it the first time.
# With --simulator, builds for the simulator instead and installs on the booted ones.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ${1:-} == --simulator ]]; then
    xcodebuild -project ios/Convoy.xcodeproj -scheme Convoy -configuration Debug -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath build/ios -skipPackagePluginValidation -quiet build
    xcrun simctl install booted build/ios/Build/Products/Debug-iphonesimulator/Convoy.app
    echo "installed on the booted simulators"
    exit 0
fi

xcodebuild -project ios/Convoy.xcodeproj -scheme Convoy -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath build/ios -skipPackagePluginValidation -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build
app=build/ios/Build/Products/Release-iphoneos/Convoy.app

list=$(mktemp)
xcrun devicectl list devices --quiet --json-output $list >/dev/null
devices=(${(f)"$(python3 -c '
import json, sys
for device in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware, connection = device["hardwareProperties"], device["connectionProperties"]
    if hardware.get("reality") == "physical" and connection.get("pairingState") == "paired" \
            and connection.get("tunnelState") != "unavailable":
        print(device["identifier"] + "\t" + device["deviceProperties"]["name"])
' $list)"})
rm -f $list
(( ${#devices} )) || { echo "no iPhone or iPad can be reached; built $app"; exit 1; }

for device in $devices; do
    name=${device#*$'\t'}
    if xcrun devicectl device install app --quiet --device ${device%%$'\t'*} $app >/dev/null 2>&1; then
        echo "installed on $name"
    else
        echo "could not install on $name: unlock it and run this again"
    fi
done
