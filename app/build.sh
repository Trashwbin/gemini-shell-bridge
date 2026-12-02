#!/bin/bash
# Assemble GeminiShellBridge.app from prebuilt universal binary (default, no Xcode CLT needed)
# or compile from app/main.swift when --compile is passed.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$DIR/GeminiShellBridge.app"
MACOS="$APP/Contents/MacOS"
RESOURCES="$APP/Contents/Resources"
PREBUILT="$DIR/prebuilt/GeminiShellBridge"

COMPILE=0
if [ "${1:-}" = "--compile" ] || [ ! -x "$PREBUILT" ]; then
  COMPILE=1
fi

if [ "$COMPILE" = "1" ]; then
  if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: swiftc not found; install Xcode Command Line Tools (xcode-select --install) to compile from source." >&2
    exit 1
  fi
  mkdir -p "$DIR/prebuilt"
  if swiftc -O -target arm64-apple-macosx12.0 "$DIR/main.swift" -o /tmp/gsb_arm64 2>/dev/null \
     && swiftc -O -target x86_64-apple-macosx12.0 "$DIR/main.swift" -o /tmp/gsb_x86_64 2>/dev/null; then
    lipo -create /tmp/gsb_arm64 /tmp/gsb_x86_64 -output "$PREBUILT"
    rm -f /tmp/gsb_arm64 /tmp/gsb_x86_64
  else
    rm -f /tmp/gsb_arm64 /tmp/gsb_x86_64
    swiftc -O "$DIR/main.swift" -o "$PREBUILT"
  fi
fi

rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
cp "$PREBUILT" "$MACOS/GeminiShellBridge"
chmod +x "$MACOS/GeminiShellBridge"
if [ -f "$DIR/AppIcon.icns" ]; then
  cp "$DIR/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi

codesign -s - --force --deep "$APP" 2>/dev/null || true
echo "built $APP ($( [ "$COMPILE" = "1" ] && echo "compiled" || echo "from prebuilt" ))"
