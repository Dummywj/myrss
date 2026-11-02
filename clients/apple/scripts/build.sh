#!/bin/bash
# Core-only verification on macOS with Command Line Tools when SwiftPM is unavailable.
# This does not build or validate MyRSSUI, the app, or the Xcode project.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="${MYRSS_BUILD_DIR:-/tmp/myrss-build/core}"
CLT_DIR="${MYRSS_CLT_DIR:-/Library/Developer/CommandLineTools}"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTC="$(xcrun --find swiftc)"
FRAMEWORK_DIR="$CLT_DIR/Library/Developer/Frameworks"
TEST_PLUGIN_DIR="$CLT_DIR/usr/lib/swift/host/plugins/testing"
TARGET="$(uname -m)-apple-macosx14.0"

case "${1:-}" in
    kit|test) ;;
    *) printf 'Usage: %s kit|test\n' "$0" >&2; exit 2 ;;
esac

mkdir -p "$BUILD_DIR"
COMMON=(-sdk "$SDK_PATH" -swift-version 6 -target "$TARGET" -parse-as-library
        -warnings-as-errors -I "$BUILD_DIR" -L "$BUILD_DIR")

build_kit() {
    "$SWIFTC" "${COMMON[@]}" -emit-module -emit-library -module-name MyRSSKit -enable-testing \
        -emit-module-path "$BUILD_DIR/MyRSSKit.swiftmodule" -o "$BUILD_DIR/libMyRSSKit.dylib" \
        -Xlinker -install_name -Xlinker @rpath/libMyRSSKit.dylib \
        "$SOURCE_DIR"/Sources/MyRSSKit/*.swift
}

build_kit
printf 'MyRSSKit: build succeeded (warnings treated as errors)\n'

if [[ "$1" == test ]]; then
    if [[ ! -d "$FRAMEWORK_DIR/Testing.framework" || ! -d "$TEST_PLUGIN_DIR" ]]; then
        printf 'The Command Line Tools Testing framework or compiler plugin is missing.\n' >&2
        exit 1
    fi
    cat > "$BUILD_DIR/TestMain.swift" <<'SWIFT'
import Testing
@main struct Runner {
    static func main() async { await Testing.__swiftPMEntryPoint() as Never }
}
SWIFT
    "$SWIFTC" "${COMMON[@]}" -module-name MyRSSKitTests -lMyRSSKit \
        -F "$FRAMEWORK_DIR" -I "$FRAMEWORK_DIR" -plugin-path "$TEST_PLUGIN_DIR" \
        -Xlinker -rpath -Xlinker "$FRAMEWORK_DIR" \
        -Xlinker -rpath -Xlinker "$BUILD_DIR" \
        -Xlinker -rpath -Xlinker "$CLT_DIR/Library/Developer/usr/lib" \
        -framework Testing "$SOURCE_DIR"/Tests/MyRSSKitTests/*.swift "$BUILD_DIR/TestMain.swift" \
        -o "$BUILD_DIR/tests"
    "$BUILD_DIR/tests"
fi
