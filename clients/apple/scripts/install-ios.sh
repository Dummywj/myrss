#!/bin/bash
# Rebuild, provision, install and launch on a paired physical iPhone or iPad. No API secrets.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="${MYRSS_IOS_BUILD_DIR:-$HOME/Library/Developer/Xcode/DerivedData/MyRSS-Device}"
TEAM="${MYRSS_DEVELOPMENT_TEAM:-M7FNUMRM94}"
BUNDLE_ID=app.myrss.yuweijie101.ios
DEVICE="${1:-}"

if [[ "$DEVICE" == --help || $# -gt 1 ]]; then
    printf 'Usage: %s [device-identifier-or-UDID | --ipad | --iphone]\n' "$0"
    printf 'Without an identifier, exactly one paired physical device must be available.\n'
    [[ "$DEVICE" == --help ]] && exit 0
    exit 2
fi

if [[ -z "$DEVICE" || "$DEVICE" == --ipad || "$DEVICE" == --iphone ]]; then
    DEVICE_JSON="$(mktemp -t myrss-devices)"
    trap 'rm -f "$DEVICE_JSON"' EXIT
    xcrun devicectl list devices --json-output "$DEVICE_JSON" >/dev/null
    DEVICE="$(python3 - "$DEVICE_JSON" "$DEVICE" <<'PY'
import json
import sys
with open(sys.argv[1]) as stream:
    devices = json.load(stream)["result"]["devices"]
requested = sys.argv[2].removeprefix("--")
available = []
for device in devices:
    hardware = device.get("hardwareProperties", {})
    connection = device.get("connectionProperties", {})
    if hardware.get("reality") != "physical" or connection.get("pairingState") != "paired":
        continue
    # CoreDevice reports a reachable device with an idle tunnel as "disconnected".
    if (connection.get("tunnelState") in (None, "unavailable")
            or device.get("visibilityClass") == "unavailable"):
        continue
    kind = (hardware.get("deviceType") or hardware.get("marketingName") or "").lower()
    if not kind.startswith(("ipad", "iphone")) or (requested and not kind.startswith(requested)):
        continue
    if udid := hardware.get("udid"):
        name = device.get("deviceProperties", {}).get("name") or hardware.get("marketingName") or kind
        available.append((name, udid))

if not available:
    sys.exit("No available paired iPhone or iPad matches. Connect the device or pass its UDID.")
if len(available) > 1:
    print("Multiple paired devices are available. Pass a UDID to select one:", file=sys.stderr)
    for name, udid in sorted(available):
        print(f"  {name}: {udid}", file=sys.stderr)
    sys.exit(2)
print(available[0][1])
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
    printf 'App installed, but launch failed. Unlock the device; if iOS or iPadOS asks, trust your Apple ID in Settings > General > VPN & Device Management.\n' >&2
    exit 1
fi
printf 'Installed and launched MyRSS. Renew with the same command before the 7-day profile expires.\n'
