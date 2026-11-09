#!/bin/bash
# Rebuild, provision, install and launch on a paired physical iPhone. No API secrets.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="${MYRSS_IOS_BUILD_DIR:-$HOME/Library/Developer/Xcode/DerivedData/MyRSS-Device}"
TEAM="${MYRSS_DEVELOPMENT_TEAM:-M7FNUMRM94}"
BUNDLE_ID=app.myrss.yuweijie101.ios
DEVICE="${1:-}"

if [[ "$DEVICE" == --help || $# -gt 1 ]]; then
    printf 'Usage: %s [device-identifier-or-UDID]\n' "$0"
    printf 'Without an identifier, exactly one paired physical device must be available.\n'
    [[ "$DEVICE" == --help ]] && exit 0
    exit 2
fi

if [[ -z "$DEVICE" ]]; then
    DEVICE_JSON="$(mktemp -t myrss-devices)"
    trap 'rm -f "$DEVICE_JSON"' EXIT
    xcrun devicectl list devices --json-output "$DEVICE_JSON" >/dev/null
    DEVICE="$(python3 - "$DEVICE_JSON" <<'PY'
import json
import sys
with open(sys.argv[1]) as stream:
    devices = json.load(stream)["result"]["devices"]
devices = [device for device in devices
           if device.get("hardwareProperties", {}).get("reality") == "physical"
           and device.get("connectionProperties", {}).get("pairingState") == "paired"]
if len(devices) != 1:
    sys.exit("Connect and pair one iPhone, or pass its identifier from xcrun devicectl list devices.")
print(devices[0]["hardwareProperties"]["udid"])
PY
)"
fi

xcodebuild -project "$SOURCE_DIR/MyRSS.xcodeproj" -scheme MyRSS \
    -configuration Release -destination "id=$DEVICE" \
    -derivedDataPath "$BUILD_DIR" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic build

APP="$BUILD_DIR/Build/Products/Release-iphoneos/MyRSS.app"
security cms -D -i "$APP/embedded.mobileprovision" | python3 -c '
import plistlib, sys
profile = plistlib.loads(sys.stdin.buffer.read())
print("Provisioning expires (UTC):", profile["ExpirationDate"].isoformat() + "Z")
'
xcrun devicectl device install app --device "$DEVICE" "$APP"
if ! xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"; then
    printf 'App installed, but launch failed. Unlock the iPhone; if iOS asks, trust your Apple ID in Settings > General > VPN & Device Management.\n' >&2
    exit 1
fi
printf 'Installed and launched MyRSS. Renew with the same command before the 7-day profile expires.\n'
