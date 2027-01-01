#!/bin/bash
# Assemble GeminiShellBridge.app from prebuilt Apple Silicon (arm64) binary (default, no Xcode CLT needed)
# or compile from app/Sources/*.swift when --compile is passed or host arch is missing from prebuilt.
# Pass --update-prebuilt to also atomically update app/prebuilt/GeminiShellBridge (maintainer flow).
# Pass --restart to kickstart com.gemini-shell-bridge.approver (note: if GSBRuntimeSHA256 or version changed, approver startup reconciles and restarts helper).
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$DIR/GeminiShellBridge.app"
PREBUILT="$DIR/prebuilt/GeminiShellBridge"
LAUNCHER_SRC="$DIR/pty_launcher.c"
LAUNCHER_PREBUILT="$DIR/prebuilt/gsb-pty-launcher"
HOST_ARCH="$(uname -m)"

binary_supports_host() {
  local bin_path="$1"
  [ -x "$bin_path" ] || return 1
  # Use native /usr/bin/file (not /usr/bin/lipo, which is an xcrun shim requiring Xcode CLT).
  local desc
  desc="$(/usr/bin/file -b "$bin_path" 2>/dev/null || true)"
  case "$desc" in
    *"$HOST_ARCH"*) return 0 ;;
    *) return 1 ;;
  esac
}

COMPILE=0
UPDATE_PREBUILT=0
RESTART_APPROVER=0
for arg in "$@"; do
  case "$arg" in
    --compile) COMPILE=1 ;;
    --update-prebuilt) COMPILE=1; UPDATE_PREBUILT=1 ;;
    --restart) RESTART_APPROVER=1 ;;
    *)
      echo "usage: $0 [--compile] [--update-prebuilt] [--restart]" >&2
      exit 2
      ;;
  esac
done

if [ "$COMPILE" = "0" ] && ! binary_supports_host "$PREBUILT"; then
  COMPILE=1
fi

LAUNCHER_COMPILE="$COMPILE"
if [ "$LAUNCHER_COMPILE" = "0" ] && ! binary_supports_host "$LAUNCHER_PREBUILT"; then
  LAUNCHER_COMPILE=1
fi

TMP_DIR="$(mktemp -d /tmp/gsb_build.XXXXXX)"
STAGE_APP="$DIR/.GeminiShellBridge.app.staging.$$"
trap 'rm -rf "$TMP_DIR" "$STAGE_APP"' EXIT

SRC_BIN="$PREBUILT"
if [ "$COMPILE" = "1" ]; then
  if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
    echo "error: Xcode Command Line Tools (swiftc) not found; run 'xcode-select --install' to compile for $HOST_ARCH." >&2
    exit 1
  fi
  tmp_out="$TMP_DIR/GeminiShellBridge"
  SWIFT_SRCS=("$DIR"/Sources/*.swift)
  if [ "$UPDATE_PREBUILT" = "1" ]; then
    # Gemini Mac App is strictly Apple Silicon (arm64); build native arm64 binary only.
    swiftc -O -lsqlite3 -module-name GeminiShellBridge -target arm64-apple-macosx14.0 "${SWIFT_SRCS[@]}" -o "$tmp_out"
  else
    swiftc -O -lsqlite3 -module-name GeminiShellBridge -target "${HOST_ARCH}-apple-macosx14.0" "${SWIFT_SRCS[@]}" -o "$tmp_out"
  fi
  chmod +x "$tmp_out"
  if [ "$UPDATE_PREBUILT" = "1" ]; then
    mkdir -p "$DIR/prebuilt"
    cp "$tmp_out" "$DIR/prebuilt/.GeminiShellBridge.tmp.$$"
    chmod +x "$DIR/prebuilt/.GeminiShellBridge.tmp.$$"
    mv -f "$DIR/prebuilt/.GeminiShellBridge.tmp.$$" "$PREBUILT"
    SRC_BIN="$PREBUILT"
  else
    SRC_BIN="$tmp_out"
  fi
fi

SRC_LAUNCHER="$LAUNCHER_PREBUILT"
if [ "$LAUNCHER_COMPILE" = "1" ]; then
  if ! command -v clang >/dev/null 2>&1; then
    echo "error: clang not found; run 'xcode-select --install' to compile gsb-pty-launcher." >&2
    exit 1
  fi
  tmp_launcher="$TMP_DIR/gsb-pty-launcher"
  if [ "$UPDATE_PREBUILT" = "1" ]; then
    clang -O2 -Wall -Wextra -arch arm64 "$LAUNCHER_SRC" -o "$tmp_launcher"
  else
    clang -O2 -Wall -Wextra "$LAUNCHER_SRC" -o "$tmp_launcher"
  fi
  chmod +x "$tmp_launcher"
  if [ "$UPDATE_PREBUILT" = "1" ]; then
    mkdir -p "$DIR/prebuilt"
    cp "$tmp_launcher" "$DIR/prebuilt/.gsb-pty-launcher.tmp.$$"
    chmod +x "$DIR/prebuilt/.gsb-pty-launcher.tmp.$$"
    mv -f "$DIR/prebuilt/.gsb-pty-launcher.tmp.$$" "$LAUNCHER_PREBUILT"
    SRC_LAUNCHER="$LAUNCHER_PREBUILT"
  else
    SRC_LAUNCHER="$tmp_launcher"
  fi
fi

if [ -f "$PREBUILT" ]; then
  PREBUILT_SHA="$(/usr/bin/shasum -a 256 "$PREBUILT" | awk '{print $1}')"
else
  PREBUILT_SHA="$(/usr/bin/shasum -a 256 "$SRC_BIN" | awk '{print $1}')"
fi

if [ -f "$LAUNCHER_PREBUILT" ]; then
  LAUNCHER_SHA="$(/usr/bin/shasum -a 256 "$LAUNCHER_PREBUILT" | awk '{print $1}')"
elif [ -f "$SRC_LAUNCHER" ]; then
  LAUNCHER_SHA="$(/usr/bin/shasum -a 256 "$SRC_LAUNCHER" | awk '{print $1}')"
else
  LAUNCHER_SHA=""
fi

APP_VERSION="$(sed -nE 's/^APP_VERSION[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$DIR/../src/config.py" | head -n 1)"
if [ -z "$APP_VERSION" ]; then
  echo "error: failed to read APP_VERSION from $DIR/../src/config.py" >&2
  exit 1
fi

MACOS="$STAGE_APP/Contents/MacOS"
RESOURCES="$STAGE_APP/Contents/Resources"
RUNTIME="$RESOURCES/runtime"
REPO_ROOT="$(cd "$DIR/.." && pwd)"
mkdir -p "$MACOS" "$RESOURCES" "$RUNTIME/src" "$RUNTIME/bin" "$RUNTIME/templates"

# Bundle self-contained Python runtime, MCP/CLI entrypoints, and LaunchAgent templates
# so GeminiShellBridge.app can live standalone in /Applications without the git repo.
cp "$REPO_ROOT"/src/*.py "$RUNTIME/src/"
if [ -d "$REPO_ROOT/src/assets" ]; then
  cp -R "$REPO_ROOT/src/assets" "$RUNTIME/src/assets"
  find "$RUNTIME/src/assets" -name ".DS_Store" -delete 2>/dev/null || true
fi
cp "$REPO_ROOT/bin/gemini-shell-bridge-mcp" "$RUNTIME/bin/gemini-shell-bridge-mcp"
cp "$REPO_ROOT/bin/gsb" "$RUNTIME/bin/gsb"
chmod +x "$RUNTIME/bin/gemini-shell-bridge-mcp" "$RUNTIME/bin/gsb"
cp "$REPO_ROOT"/templates/*.plist "$RUNTIME/templates/"
if [ -d "$REPO_ROOT/skills" ]; then
  mkdir -p "$RUNTIME/skills"
  cp -R "$REPO_ROOT/skills/." "$RUNTIME/skills/"
  find "$RUNTIME/skills" -name ".DS_Store" -delete 2>/dev/null || true
fi

RUNTIME_SHA="$(python3 - "$RUNTIME" <<'PY'
import hashlib, sys
from pathlib import Path
base = Path(sys.argv[1])
rels = []
for p in sorted(base.rglob("*")):
    if not p.is_file():
        continue
    if "__pycache__" in p.parts or p.suffix == ".pyc" or p.name == ".DS_Store":
        continue
    rels.append(p.relative_to(base).as_posix())
h = hashlib.sha256()
for rel in sorted(set(rels)):
    h.update(rel.encode("utf-8"))
    h.update(b"\0")
    h.update((base / rel).read_bytes())
    h.update(b"\0")
print(h.hexdigest())
PY
)"

cp "$DIR/Info.plist" "$STAGE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$STAGE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_VERSION" "$STAGE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :GSBPrebuiltSHA256" "$STAGE_APP/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :GSBPrebuiltSHA256 string $PREBUILT_SHA" "$STAGE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :GSBLauncherSHA256" "$STAGE_APP/Contents/Info.plist" >/dev/null 2>&1 || true
if [ -n "$LAUNCHER_SHA" ]; then
  /usr/libexec/PlistBuddy -c "Add :GSBLauncherSHA256 string $LAUNCHER_SHA" "$STAGE_APP/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Delete :GSBRuntimeSHA256" "$STAGE_APP/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :GSBRuntimeSHA256 string $RUNTIME_SHA" "$STAGE_APP/Contents/Info.plist"
cp "$SRC_BIN" "$MACOS/GeminiShellBridge"
chmod +x "$MACOS/GeminiShellBridge"
cp "$SRC_LAUNCHER" "$MACOS/gsb-pty-launcher"
chmod +x "$MACOS/gsb-pty-launcher"
if [ -f "$DIR/AppIcon.icns" ]; then
  cp "$DIR/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi
if [ -f "$DIR/CapsuleIcon.png" ]; then
  cp "$DIR/CapsuleIcon.png" "$RESOURCES/CapsuleIcon.png"
fi
if [ -d "$DIR/Resources" ]; then
  for lproj in "$DIR"/Resources/*.lproj; do
    [ -d "$lproj" ] || continue
    cp -R "$lproj" "$RESOURCES/"
  done
  find "$RESOURCES" -maxdepth 2 -name ".DS_Store" -delete 2>/dev/null || true
fi

RESOURCES_SHA="$(python3 - "$DIR/Resources" <<'PY'
import hashlib, sys
from pathlib import Path
base = Path(sys.argv[1])
rels = []
if base.is_dir():
    for lproj in sorted(base.glob("*.lproj")):
        if not lproj.is_dir():
            continue
        for p in sorted(lproj.rglob("*")):
            if not p.is_file() or p.name == ".DS_Store":
                continue
            rels.append(p.relative_to(base).as_posix())
if rels:
    h = hashlib.sha256()
    for rel in sorted(set(rels)):
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        h.update((base / rel).read_bytes())
        h.update(b"\0")
    print(h.hexdigest())
PY
)"
/usr/libexec/PlistBuddy -c "Delete :GSBResourcesSHA256" "$STAGE_APP/Contents/Info.plist" >/dev/null 2>&1 || true
if [ -n "$RESOURCES_SHA" ]; then
  /usr/libexec/PlistBuddy -c "Add :GSBResourcesSHA256 string $RESOURCES_SHA" "$STAGE_APP/Contents/Info.plist"
fi

resolve_codesign_identity() {
  # 1. Explicit env override (set GSB_CODESIGN_IDENTITY=- to force ad-hoc)
  if [ -n "${GSB_CODESIGN_IDENTITY:-}" ]; then
    echo "$GSB_CODESIGN_IDENTITY"
    return 0
  fi
  # 2. User-saved preferred identity in GSB data dir
  local data_dir="${GSB_DATA_DIR:-$HOME/Library/Application Support/gemini-shell-bridge}"
  local id_file="$data_dir/codesign-identity"
  if [ -f "$id_file" ]; then
    local saved
    saved="$(head -n 1 "$id_file" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [ -n "$saved" ]; then
      echo "$saved"
      return 0
    fi
  fi
  # 3. Auto-detect trusted local code-signing cert (avoids TCC reset across rebuilds)
  local identities
  identities="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null || true)"
  local candidate
  for candidate in "GeminiShellBridge Local" "Bridge Local Developer"; do
    local hash
    hash="$(printf '%s\n' "$identities" | grep -F "\"$candidate\"" | head -n 1 | awk '{print $2}')"
    if [ -n "$hash" ]; then
      echo "$hash"
      return 0
    fi
  done
  # 4. Fallback to ad-hoc signing
  echo "-"
}

SIGN_ID="$(resolve_codesign_identity)"
if [ "$SIGN_ID" = "-" ]; then
  /usr/bin/codesign -s - --force --deep "$STAGE_APP" >/dev/null
  SIGN_DESC="ad-hoc"
else
  SIGN_ERR_LOG="$TMP_DIR/codesign.err"
  if /usr/bin/codesign -s "$SIGN_ID" --force --deep "$STAGE_APP" >/dev/null 2>"$SIGN_ERR_LOG"; then
    SIGN_DESC="$(/usr/bin/codesign -dvv "$STAGE_APP" 2>&1 | sed -nE 's/^Authority=(.+)$/\1/p' | head -n 1)"
    SIGN_DESC="${SIGN_DESC:-$SIGN_ID}"
  else
    echo "warning: codesign with identity '$SIGN_ID' failed ($(tr '\n' ' ' < "$SIGN_ERR_LOG")); falling back to ad-hoc signing" >&2
    /usr/bin/codesign -s - --force --deep "$STAGE_APP" >/dev/null
    SIGN_DESC="ad-hoc (fallback)"
  fi
fi

OLD_APP="$DIR/.GeminiShellBridge.app.old.$$"
if [ -d "$APP" ]; then
  mv "$APP" "$OLD_APP"
fi
if ! mv "$STAGE_APP" "$APP"; then
  if [ -d "$OLD_APP" ]; then
    mv "$OLD_APP" "$APP" || true
  fi
  echo "error: failed to move staged app bundle into place ($APP)" >&2
  exit 1
fi
rm -rf "$OLD_APP"
echo "built $APP ($( [ "$COMPILE" = "1" ] && echo "compiled" || echo "from prebuilt" ), sha=${PREBUILT_SHA:0:12}, signed=$SIGN_DESC)"
if command -v launchctl >/dev/null 2>&1; then
  APPROVER_SVC="gui/$(id -u)/com.gemini-shell-bridge.approver"
  APPROVER_PRINT="$(launchctl print "$APPROVER_SVC" 2>/dev/null || true)"
  if [ -n "$APPROVER_PRINT" ]; then
    if [ "$RESTART_APPROVER" = "1" ]; then
      if launchctl kickstart -k "$APPROVER_SVC" >/dev/null 2>&1; then
        echo "restarted com.gemini-shell-bridge.approver"
      else
        echo "warning: failed to restart $APPROVER_SVC; run manually: launchctl kickstart -k $APPROVER_SVC" >&2
      fi
    elif printf '%s\n' "$APPROVER_PRINT" | grep -q "state = running"; then
      echo "note: com.gemini-shell-bridge.approver is running with the old bundle; restart it (or pass --restart) to avoid stale TCC / CGEventTap lockout: launchctl kickstart -k $APPROVER_SVC" >&2
    fi
  elif [ "$RESTART_APPROVER" = "1" ]; then
    echo "note: com.gemini-shell-bridge.approver is not loaded; skipped --restart" >&2
  fi
fi
