#!/bin/bash
# Build GeminiShellBridge.app (unified LSUIElement bundle) and ad-hoc sign it.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$DIR/GeminiShellBridge.app"
MACOS="$APP/Contents/MacOS"
RESOURCES="$APP/Contents/Resources"

rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
if [ -f "$DIR/AppIcon.icns" ]; then
  cp "$DIR/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi
swiftc -O "$DIR/main.swift" -o "$MACOS/GeminiShellBridge"
codesign -s - --force --deep "$APP" 2>/dev/null || true
echo "built $APP"
