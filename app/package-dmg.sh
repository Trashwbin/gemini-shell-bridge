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
SKIP_BUILD=0
SIGN_IDENTITY="${RELEASE_CODESIGN_IDENTITY:--}"
NOTARIZE_PROFILE=""
ALSO_ZIP=0

usage() {
  cat <<'EOF'
Usage: app/package-dmg.sh [options]

Options:
  --compile                  Compile Swift/C sources instead of using app/prebuilt/
  --skip-build               Package existing app/GeminiShellBridge.app without rebuilding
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
    --skip-build)
      SKIP_BUILD=1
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

if [ "$SKIP_BUILD" = "0" ]; then
  echo "==> Building GeminiShellBridge.app v${APP_VERSION}..."
  "$DIR/build.sh" "${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}"
else
  echo "==> Using existing GeminiShellBridge.app (--skip-build)..."
fi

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

# Render Retina DMG background image with drag-and-replace & permission upgrade guidance
BG_DIR="$STAGE_DIR/.background"
BG_PNG="$BG_DIR/dmg-bg.png"
mkdir -p "$BG_DIR"
HAS_DMG_BG=0
if [ -f "$DIR/scripts/render_dmg_bg.swift" ] && command -v swift >/dev/null 2>&1; then
  echo "==> Rendering DMG installer background..."
  if swift "$DIR/scripts/render_dmg_bg.swift" "$BG_PNG" "$APP_VERSION"; then
    HAS_DMG_BG=1
  else
    echo "warning: failed to render DMG background; continuing with plain layout" >&2
  fi
fi

VOL_NAME="Gemini Shell Bridge ${APP_VERSION}"
RW_DMG="$TMP_DIR/${BASE_NAME}-rw.dmg"
MOUNT_DEV=""
cleanup_dmg_tmp() {
  if [ -n "$MOUNT_DEV" ]; then
    /usr/bin/hdiutil detach "$MOUNT_DEV" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$MOUNT_DEV" -force -quiet 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup_dmg_tmp EXIT

echo "==> Creating compressed DMG: $DMG_PATH"
rm -f "$DMG_PATH" "$RW_DMG"
/usr/bin/hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGE_DIR" \
  -fs HFS+ \
  -ov \
  -format UDRW \
  "$RW_DMG" >/dev/null

if [ "$HAS_DMG_BG" = "1" ]; then
  ATTACH_OUT="$(/usr/bin/hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" 2>/dev/null || true)"
  MOUNT_DEV="$(printf '%s\n' "$ATTACH_OUT" | awk '$1 ~ /^\/dev\/disk/ {print $1; exit}')"
  MOUNT_POINT="$(printf '%s\n' "$ATTACH_OUT" | sed -nE 's|^/dev/disk[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+(/Volumes/.+)$|\1|p' | head -n 1)"
  if [ -n "$MOUNT_DEV" ] && [ -n "$MOUNT_POINT" ]; then
    echo "==> Styling DMG Finder window layout..."
    STYLING_DONE=0
    if [ -f "$DIR/scripts/write_dmg_ds_store.py" ] && command -v uvx >/dev/null 2>&1; then
      if uvx --from dmgbuild python3 "$DIR/scripts/write_dmg_ds_store.py" "$MOUNT_POINT" ".background/dmg-bg.png"; then
        STYLING_DONE=1
      else
        echo "warning: Python .DS_Store writer failed; falling back to Finder AppleScript" >&2
      fi
    fi
    if [ "$STYLING_DONE" = "1" ]; then
      DS_CHECK="$(python3 - "$MOUNT_POINT/.DS_Store" <<'PYDS'
import plistlib, sys
from pathlib import Path
p = Path(sys.argv[1])
if not p.exists():
    print("missing")
    sys.exit(0)
b = p.read_bytes()
idx = b.find(b"bplist00")
while idx != -1:
    for end in range(idx + 50, min(len(b) + 1, idx + 8192)):
        try:
            d = plistlib.loads(b[idx:end])
            if isinstance(d, dict) and "backgroundType" in d:
                bt = d.get("backgroundType")
                sz = d.get("iconSize")
                has_img = "backgroundImageAlias" in d
                print(f"ok:{bt}:{sz}:{has_img}")
                sys.exit(0)
        except Exception:
            pass
    idx = b.find(b"bplist00", idx + 8)
print("no-icvp")
PYDS
)"
      case "$DS_CHECK" in
        ok:2:*:True)
          echo "==> Verified DMG Finder layout (.DS_Store: $DS_CHECK)"
          ;;
        *)
          echo "warning: Python .DS_Store verification failed ($DS_CHECK)" >&2
          ;;
      esac
    elif ! OSA_ERR="$(/usr/bin/osascript - "$MOUNT_POINT" <<'OSA' 2>&1
on run argv
  set mountPoint to item 1 of argv
  set targetAlias to POSIX file mountPoint as alias
  set bgAlias to POSIX file (mountPoint & "/.background/dmg-bg.png") as alias
  tell application "Finder"
    set targetDisk to disk (name of item targetAlias)
    tell targetDisk
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set the bounds of container window to {200, 120, 860, 520}
      set viewOptions to the icon view options of container window
      set arrangement of viewOptions to not arranged
      set icon size of viewOptions to 112
      set text size of viewOptions to 13
      set background picture of viewOptions to bgAlias
      set position of item "GeminiShellBridge.app" of container window to {180, 175}
      set position of item "Applications" of container window to {480, 175}
      close
      open
      update without registering applications
      delay 2
    end tell
  end tell
end run
OSA
)"; then
      echo "warning: Finder layout customization skipped: $OSA_ERR" >&2
    else
      DS_CHECK="$(python3 - "$MOUNT_POINT/.DS_Store" <<'PYDS'
import plistlib, sys
from pathlib import Path
p = Path(sys.argv[1])
if not p.exists():
    print("missing")
    sys.exit(0)
b = p.read_bytes()
idx = b.find(b"bplist00")
while idx != -1:
    for end in range(idx + 50, min(len(b) + 1, idx + 8192)):
        try:
            d = plistlib.loads(b[idx:end])
            if isinstance(d, dict) and "backgroundType" in d:
                bt = d.get("backgroundType")
                sz = d.get("iconSize")
                has_img = "backgroundImageAlias" in d or "dmg-bg.png" in b.decode("latin1", "ignore")
                print(f"ok:{bt}:{sz}:{has_img}")
                sys.exit(0)
        except Exception:
            pass
    idx = b.find(b"bplist00", idx + 8)
print("no-icvp")
PYDS
)"
      case "$DS_CHECK" in
        ok:2:*:True)
          echo "==> Verified DMG Finder layout (.DS_Store: $DS_CHECK)"
          ;;
        *)
          echo "warning: Finder layout may not have persisted to .DS_Store ($DS_CHECK)" >&2
          ;;
      esac
    fi
    sync
    /usr/bin/hdiutil detach "$MOUNT_DEV" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$MOUNT_DEV" -force -quiet 2>/dev/null || true
    MOUNT_DEV=""
  fi
fi

/usr/bin/hdiutil convert \
  "$RW_DMG" \
  -format UDZO \
  -imagekey zlib-level=9 \
  -ov \
  -o "$DMG_PATH" >/dev/null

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
