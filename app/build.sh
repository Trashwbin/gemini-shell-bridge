#!/bin/bash
# Assemble GeminiShellBridge.app from prebuilt universal binary (default, no Xcode CLT needed)
# or compile from app/main.swift when --compile is passed or host arch is missing from prebuilt.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$DIR/GeminiShellBridge.app"
MACOS="$APP/Contents/MacOS"
RESOURCES="$APP/Contents/Resources"
PREBUILT="$DIR/prebuilt/GeminiShellBridge"
HOST_ARCH="$(uname -m)"

prebuilt_supports_host() {
  [ -x "$PREBUILT" ] || return 1
  local archs
  archs="$(lipo -archs "$PREBUILT" 2>/dev/null || true)"
  case " $archs " in
    *" $HOST_ARCH "*) return 0 ;;
    *) return 1 ;;
  esac
}

COMPILE=0
if [ "${1:-}" = "--compile" ] || ! prebuilt_supports_host; then
  COMPILE=1
fi

if [ "$COMPILE" = "1" ]; then
  if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: swiftc not found; install Xcode Command Line Tools (xcode-select --install) to compile for $HOST_ARCH." >&2
    exit 1
  fi
  mkdir -p "$DIR/prebuilt"
  tmp_arm64="$(mktemp /tmp/gsb_arm64.XXXXXX)"
  tmp_x86_64="$(mktemp /tmp/gsb_x86_64.XXXXXX)"
  trap 'rm -f "$tmp_arm64" "$tmp_x86_64"' EXIT
  if swiftc -O -target arm64-apple-macosx14.0 "$DIR/main.swift" -o "$tmp_arm64" 2>/dev/null \
     && swiftc -O -target x86_64-apple-macosx14.0 "$DIR/main.swift" -o "$tmp_x86_64" 2>/dev/null; then
    lipo -create "$tmp_arm64" "$tmp_x86_64" -output "$PREBUILT"
  else
    swiftc -O "$DIR/main.swift" -o "$PREBUILT"
  fi
  chmod +x "$PREBUILT"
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
