#!/bin/sh
set -e
cd "$(dirname "$0")"
APP="Pocketknife.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 \
    -o "$APP/Contents/MacOS/Pocketknife" \
    Sources/DisplayManager.swift Sources/NTFSManager.swift Sources/BrightnessManager.swift Sources/SignatureManager.swift Sources/AppDelegate.swift Sources/main.swift \
    -framework AppKit -framework IOKit -framework CoreGraphics -framework ServiceManagement
codesign --force --deep --sign - "$APP" 2>/dev/null || true
echo "built $(pwd)/$APP"
