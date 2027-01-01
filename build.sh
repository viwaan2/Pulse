#!/bin/bash
set -eu
cd "$(dirname "$0")"
if ! command -v blood >/dev/null && [ -x ../blood-sdk/blood ]; then
    export PATH="$PWD/../blood-sdk:$PATH"
fi
command -v blood >/dev/null || { echo "Install Blood 0.0.30 and add blood to PATH." >&2; exit 1; }
if [ -z "${BLOOD_CACHE_DIR:-}" ]; then
    BLOOD_CACHE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pulse-blood.XXXXXXXX")
    export BLOOD_CACHE_DIR
    trap 'rm -rf "$BLOOD_CACHE_DIR"' EXIT
fi
mkdir -p build
blood check
blood test
blood lint
blood build pulse --emit staticlib --emit-header build/pulse.h -o build/libpulse.a
swiftc -target arm64-apple-macosx15.0 -O -module-cache-path build/modules -parse-as-library -import-objc-header build/pulse.h Search.swift Setup.swift IndexStore.swift DirectoryIndex.swift IndexSession.swift Ember.swift LauncherController.swift Pulse.swift build/libpulse.a -o build/Pulse
bundle=build/Pulse.app
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp Resources/Pulse.icns "$bundle/Contents/Resources/Pulse.icns"
cp Info.plist "$bundle/Contents/Info.plist"
cp build/Pulse build/Pulse.next
mv build/Pulse.next "$bundle/Contents/MacOS/Pulse"
codesign --force --sign - "$bundle"
