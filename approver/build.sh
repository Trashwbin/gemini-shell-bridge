#!/bin/bash
# Build GeminiApprover.app (LSUIElement bundle) and ad-hoc sign it.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$DIR/GeminiApprover.app"
MACOS="$APP/Contents/MacOS"

rm -rf "$APP"
mkdir -p "$MACOS"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
swiftc -O "$DIR/main.swift" -o "$MACOS/GeminiApprover"
codesign -s - --force --deep "$APP" 2>/dev/null || true
echo "built $APP"
