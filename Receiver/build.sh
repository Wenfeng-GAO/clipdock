#!/bin/bash
# Run from the repository root with bash Receiver/build.sh.
set -euo pipefail

export MACOSX_DEPLOYMENT_TARGET=14.0
arch="$(uname -m)"
app="$PWD/build/ClipDock Receiver.app"
bin="$app/Contents/MacOS"
assets="$app/Contents/Resources"
icons="$PWD/build/Receiver.iconset"
mkdir -p "$bin" "$assets" "$icons"
cp Receiver/Mac/Info.plist "$app/Contents/Info.plist"
cp ClipDock/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png "$icons/icon_512x512@2x.png"
iconutil -c icns "$icons" -o "$assets/AppIcon.icns"
CGO_CFLAGS="-O2 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
  go -C Receiver/server build -trimpath -ldflags="-s -w" -o "$bin/ClipDockServer" .
xcrun swiftc -target "$arch-apple-macosx$MACOSX_DEPLOYMENT_TARGET" -parse-as-library -O \
  -swift-version 5 Receiver/Mac/ClipDockReceiver.swift -o "$bin/ClipDockReceiver"
codesign --force --sign - "$bin/ClipDockServer"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
