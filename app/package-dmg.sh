#!/bin/bash
# Package GeminiShellBridge.app into a distributable macOS .dmg (and optional .zip)
# under dist/ for GitHub Releases.
#
# By default, builds with ad-hoc signing (GSB_CODESIGN_IDENTITY=-) so a maintainer's
# local self-signed cert (e.g. "GeminiShellBridge Local") is never leaked into a
# public Release artifact. Pass --sign "Developer ID Application: ..." (and optionally
# --notarize <keychain-profile>) when publishing with an Apple Developer account.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$DIR/.." && pwd)"
OUT_DIR="$REPO_ROOT/dist"
BUILD_ARGS=()
SIGN_IDENTITY="${RELEASE_CODESIGN_IDENTITY:--}"
NOTARIZE_PROFILE=""
ALSO_ZIP=0

usage() {
  cat <<'EOF'
Usage: app/package-dmg.sh [options]

Options:
  --compile                  Compile Swift/C sources instead of using app/prebuilt/
  --zip                      Also create a ditto-archived .zip alongside the .dmg
  --sign <identity>          Codesign identity (default: "-" ad-hoc; or "Developer ID Application: ...")
  --notarize <profile>       Notarize & staple the DMG via `xcrun notarytool` keychain profile
  --out-dir <dir>            Output directory (default: dist/)
  -h, --help                 Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --compile)
      BUILD_ARGS+=(--compile)
      shift
      ;;
    --zip)
      ALSO_ZIP=1
      shift
      ;;
    --sign)
      [ $# -ge 2 ] || { echo "error: --sign requires an argument" >&2; exit 2; }
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --notarize)
      [ $# -ge 2 ] || { echo "error: --notarize requires a keychain profile name" >&2; exit 2; }
      NOTARIZE_PROFILE="$2"
      shift 2
      ;;
    --out-dir)
      [ $# -ge 2 ] || { echo "error: --out-dir requires a directory path" >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -n "$NOTARIZE_PROFILE" ] && [ "$SIGN_IDENTITY" = "-" ]; then
  echo "error: --notarize requires a Developer ID signing identity via --sign" >&2
  exit 2
fi

APP_VERSION="$(sed -nE 's/^APP_VERSION[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$REPO_ROOT/src/config.py" | head -n 1)"
if [ -z "$APP_VERSION" ]; then
  echo "error: failed to read APP_VERSION from $REPO_ROOT/src/config.py" >&2
  exit 1
fi

ARCH="arm64"
BASE_NAME="GeminiShellBridge-${APP_VERSION}-${ARCH}"
DMG_PATH="$OUT_DIR/${BASE_NAME}.dmg"
ZIP_PATH="$OUT_DIR/${BASE_NAME}.zip"
SUMS_PATH="$OUT_DIR/SHA256SUMS.txt"

TMP_DIR="$(mktemp -d /tmp/gsb_dmg.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Building GeminiShellBridge.app v${APP_VERSION}..."
"$DIR/build.sh" "${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}"

APP_SRC="$DIR/GeminiShellBridge.app"
STAGE_DIR="$TMP_DIR/stage"
STAGE_APP="$STAGE_DIR/GeminiShellBridge.app"
mkdir -p "$STAGE_DIR" "$OUT_DIR"

# Copy app bundle preserving macOS metadata/symlinks cleanly so local workspace signing stays untouched
/usr/bin/ditto "$APP_SRC" "$STAGE_APP"
find "$STAGE_APP" -name ".DS_Store" -delete 2>/dev/null || true

# Re-sign the staged copy for distribution (never ship a local self-signed dev cert)
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> Re-signing staged bundle with ad-hoc signature..."
  /usr/bin/codesign --force --deep -s - "$STAGE_APP" >/dev/null 2>&1
else
  echo "==> Re-signing staged bundle with Hardened Runtime ($SIGN_IDENTITY)..."
  /usr/bin/codesign --force --options runtime --timestamp -s "$SIGN_IDENTITY" \
    "$STAGE_APP/Contents/MacOS/gsb-pty-launcher"
  /usr/bin/codesign --force --options runtime --timestamp -s "$SIGN_IDENTITY" \
    "$STAGE_APP/Contents/MacOS/GeminiShellBridge"
  /usr/bin/codesign --force --options runtime --timestamp -s "$SIGN_IDENTITY" \
    "$STAGE_APP"
fi

echo "==> Verifying app bundle signature..."
/usr/bin/codesign --verify --deep --strict "$STAGE_APP"

# Add /Applications symlink for drag-and-drop installation
ln -s /Applications "$STAGE_DIR/Applications"

echo "==> Creating compressed DMG: $DMG_PATH"
rm -f "$DMG_PATH"
/usr/bin/hdiutil create \
  -volname "Gemini Shell Bridge ${APP_VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null

if [ "$SIGN_IDENTITY" != "-" ]; then
  echo "==> Signing DMG..."
  /usr/bin/codesign --force --timestamp -s "$SIGN_IDENTITY" "$DMG_PATH"
fi

if [ -n "$NOTARIZE_PROFILE" ]; then
  echo "==> Submitting DMG for Apple notarization (profile=$NOTARIZE_PROFILE)..."
  /usr/bin/xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARIZE_PROFILE" --wait
  echo "==> Stapling notarization ticket..."
  /usr/bin/xcrun stapler staple "$DMG_PATH"
  /usr/bin/xcrun stapler validate "$DMG_PATH"
fi

echo "==> Verifying DMG integrity..."
/usr/bin/hdiutil verify "$DMG_PATH" >/dev/null

ARTIFACTS=("$DMG_PATH")

if [ "$ALSO_ZIP" = "1" ]; then
  echo "==> Creating ditto ZIP: $ZIP_PATH"
  rm -f "$ZIP_PATH"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$STAGE_APP" "$ZIP_PATH"
  ARTIFACTS+=("$ZIP_PATH")
fi

(
  cd "$OUT_DIR"
  /usr/bin/shasum -a 256 "$(basename "$DMG_PATH")" \
    $( [ "$ALSO_ZIP" = "1" ] && basename "$ZIP_PATH" || true ) \
    > "$SUMS_PATH"
)

echo ""
echo "Release artifacts ready in $OUT_DIR:"
for f in "${ARTIFACTS[@]}" "$SUMS_PATH"; do
  size="$(ls -lh "$f" | awk '{print $5}')"
  echo "  - $f ($size)"
done
echo ""
cat "$SUMS_PATH"
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo ""
  echo "Note: ad-hoc signed (not notarized). First-time users downloading from GitHub Release"
  echo "may need to run: xattr -cr /Applications/GeminiShellBridge.app"
fi
