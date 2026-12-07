#!/bin/bash
# Stage 4: atomic bundle assembly in mktemp, zero-warning ObjC++ host
# (engine/src/host/port_app.mm + host/port_config.h), config parity & live-process
# guards, engine_tree_sha stamp, strict deep codesign, rollback-safe install.
set -euo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"; source "$PROJ/scripts/port.env"
ENG="$PROJ/engine"; FFMPEG_DIR="$PROJ/stage/ffmpeg"; ANGLE_DIR="$PROJ/stage/angle"; GLES_BUILD="$PROJ/stage/build-gles"
GAME_DIR="${GAME_DIR:-$GAME_DIR_DEFAULT}"
APP_OUT_DIR="${APP_OUT_DIR:-$HOME/Applications}"
APP_BUNDLE="$APP_OUT_DIR/$APP_NAME.app"

if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
  echo "ERROR: $EXEC_NAME is currently running; refuse to overwrite live .app" >&2
  exit 1
fi

PORT_CFG_H="$PROJ/host/port_config.h"
[[ -f "$PORT_CFG_H" ]] || { echo "ERROR: missing $PORT_CFG_H" >&2; exit 1; }
BUNDLE_ID="$BUNDLE_ID" EXEC_NAME="$EXEC_NAME" SUPPORT_DIR="$SUPPORT_DIR" SAVE_SUBDIR="$SAVE_SUBDIR" PACK_NAME="$PACK_NAME" \
python3 - "$PORT_CFG_H" <<'PY'
import os, re, sys

cfg_path = sys.argv[1]
with open(cfg_path, "r", encoding="utf-8") as f:
    text = f.read()

text_no_block = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
defs = {}
for raw_line in text_no_block.splitlines():
    line = re.sub(r"//.*$", "", raw_line).strip()
    m = re.match(r'^#\s*define\s+(PORT_[A-Z0-9_]+)\s+"((?:\\.|[^"\\])*)"\s*$', line)
    if m:
        defs[m.group(1)] = bytes(m.group(2), "utf-8").decode("unicode_escape")

def pick(*names):
    for n in names:
        if n in defs:
            return defs[n]
    return None

errors = []
for env_key, names, required in [
    ("EXEC_NAME", ("PORT_CFG_EXEC_NAME", "PORT_EXEC_NAME"), True),
    ("SUPPORT_DIR", ("PORT_CFG_SUPPORT_DIR", "PORT_SUPPORT_DIR"), True),
    ("SAVE_SUBDIR", ("PORT_CFG_SAVE_SUBDIR", "PORT_SAVE_SUBDIR"), True),
    ("BUNDLE_ID", ("PORT_CFG_BUNDLE_ID", "PORT_BUNDLE_ID"), False),
]:
    env_val = os.environ.get(env_key, "")
    if not env_val:
        errors.append(f"port.env {env_key} is empty")
        continue
    cfg_val = pick(*names)
    if cfg_val is None:
        if required:
            errors.append(f"{cfg_path} missing {names[0]}/{names[1]}")
    elif cfg_val != env_val:
        errors.append(f"mismatch for {env_key}: port.env={env_val!r} vs port_config.h={cfg_val!r}")

pack_env = os.environ.get("PACK_NAME", "")
pack_cfg = pick("PORT_CFG_PACK_NAME", "PORT_PACK_NAME")
pack_hint = pick("PORT_CFG_PACK_HINT", "PORT_PACK_HINT")
if not pack_env:
    errors.append("port.env PACK_NAME is empty")
elif pack_cfg is not None:
    if pack_cfg != pack_env:
        errors.append(f"mismatch for PACK_NAME: port.env={pack_env!r} vs port_config.h={pack_cfg!r}")
elif pack_hint is not None:
    if pack_env not in pack_hint:
        errors.append(f"mismatch for PACK_NAME: port.env={pack_env!r} not referenced in PORT_PACK_HINT={pack_hint!r}")
else:
    errors.append(f"{cfg_path} missing PORT_CFG_PACK_NAME / PORT_PACK_NAME / PORT_PACK_HINT")

if errors:
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(1)
PY

ENG_SHA="$(find "$ENG/src" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
[[ -f "$GLES_BUILD/libartemis_core.a" ]] || { echo "ERROR: missing $GLES_BUILD/libartemis_core.a (run test_engine.sh first)" >&2; exit 1; }
if [[ "$(cat "$GLES_BUILD/libartemis_core.a.sha256" 2>/dev/null || true)" != "$ENG_SHA" ]]; then
  echo "ERROR: stale $GLES_BUILD/libartemis_core.a vs engine_tree_sha=$ENG_SHA (run test_engine.sh first)" >&2
  exit 1
fi

mkdir -p "$PROJ/state/checkpoints"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BUNDLE="$WORK/$APP_NAME.app"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Frameworks" "$BUNDLE/Contents/Resources/zh-Hans.lproj"

if [[ -n "$GAME_EXE" && -f "$GAME_DIR/$GAME_EXE" ]]; then
  echo "[Stage 4] Extracting icon from $GAME_EXE..."
  python3 "$PROJ/scripts/extract_exe_icon.py" "$GAME_DIR/$GAME_EXE" "$BUNDLE/Contents/Resources/AppIcon.icns"
elif [[ -n "$ICON_FALLBACK" && -f "$ICON_FALLBACK" ]]; then
  cp -f "$ICON_FALLBACK" "$BUNDLE/Contents/Resources/AppIcon.icns"
else
  python3 "$PROJ/scripts/extract_exe_icon.py" "" "$BUNDLE/Contents/Resources/AppIcon.icns"
fi

if [[ -f "$PROJ/resources/full_cg_unlock.zip" ]]; then
  echo "[Stage 4] Validating and bundling resources/full_cg_unlock.zip (whitelist: saveg.dat only)..."
  UNZIP_LIST="$(unzip -Z1 "$PROJ/resources/full_cg_unlock.zip")"
  if [[ "$UNZIP_LIST" != "saveg.dat" ]]; then
    echo "ERROR: $PROJ/resources/full_cg_unlock.zip must contain ONLY 'saveg.dat', got:" >&2
    printf '%s\n' "$UNZIP_LIST" >&2
    exit 1
  fi
  python3 - "$PROJ/resources/full_cg_unlock.zip" <<'PY'
import sys, zipfile

zpath = sys.argv[1]
with zipfile.ZipFile(zpath, "r") as zf:
    names = zf.namelist()
    if names != ["saveg.dat"]:
        print(f"ERROR: {zpath} namelist must be ['saveg.dat'], got {names!r}", file=sys.stderr)
        sys.exit(1)
    bad = zf.testzip()
    if bad is not None:
        print(f"ERROR: corrupted zip entry in {zpath}: {bad}", file=sys.stderr)
        sys.exit(1)
    raw = zf.read("saveg.dat")
    if len(raw) < 16 or raw[:4] != b"BOWG":
        print(f"ERROR: saveg.dat in {zpath} is not a valid BOWG global bank (len={len(raw)})", file=sys.stderr)
        sys.exit(1)
PY
  cp -f "$PROJ/resources/full_cg_unlock.zip" "$BUNDLE/Contents/Resources/full_cg_unlock.zip"
fi

cp -f "$ANGLE_DIR/lib/libEGL.dylib" "$ANGLE_DIR/lib/libGLESv2.dylib" "$BUNDLE/Contents/Frameworks/"
chmod 755 "$BUNDLE/Contents/Frameworks/"*.dylib
install_name_tool -id "@rpath/libEGL.dylib"    "$BUNDLE/Contents/Frameworks/libEGL.dylib"
install_name_tool -id "@rpath/libGLESv2.dylib" "$BUNDLE/Contents/Frameworks/libGLESv2.dylib"

cat > "$BUNDLE/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
	<key>CFBundleDisplayName</key><string>$APP_NAME</string>
	<key>CFBundleExecutable</key><string>$EXEC_NAME</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>$APP_NAME</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
	<key>CFBundleVersion</key><string>$APP_BUILD</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.adventure-games</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PL
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"
printf 'CFBundleName = "%s";\nCFBundleDisplayName = "%s";\n' "$APP_NAME" "$APP_NAME" > "$BUNDLE/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
printf '\n' > "$BUNDLE/Contents/Resources/zh-Hans.lproj/Localizable.strings"
{
  echo "base=$(cat "$ENG/BASE_COMMIT" 2>/dev/null || echo unknown)"
  echo "engine_tree_sha=$ENG_SHA"
} > "$BUNDLE/Contents/Resources/engine-base.txt"

echo "[Stage 4] Compiling $EXEC_NAME (-Wall -Wextra -Werror)..."
xcrun --sdk macosx clang++ -ObjC++ -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror \
  -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK_PATH" \
  -DARTC_HAS_GLES=1 -DARTC_HAS_FFMPEG=1 -DARTC_AUDIO_APPLE=1 \
  -DPORT_ENV_PACK_NAME="\"$PACK_NAME\"" \
  -I "$PROJ/host" -I "$ENG/src" -I "$ENG/src/render" -I "$ENG/third_party" -I "$ENG/third_party/lua-5.1.5/src" \
  -I "$ANGLE_DIR/include" -I "$FFMPEG_DIR/include" \
  "$ENG/src/host/port_app.mm" \
  "$GLES_BUILD/libartemis_core.a" "$GLES_BUILD/liblua51.a" \
  "$FFMPEG_DIR/lib/libavformat.a" "$FFMPEG_DIR/lib/libavcodec.a" "$FFMPEG_DIR/lib/libswresample.a" \
  "$FFMPEG_DIR/lib/libswscale.a" "$FFMPEG_DIR/lib/libavutil.a" \
  -L "$BUNDLE/Contents/Frameworks" -lGLESv2 -lEGL -lz \
  -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
  -framework Cocoa -framework Metal -framework QuartzCore -framework IOSurface -framework CoreAudio \
  -framework AudioToolbox -framework AVFoundation -framework CoreGraphics -framework Foundation \
  -o "$BUNDLE/Contents/MacOS/$EXEC_NAME"

xattr -cr "$BUNDLE" 2>/dev/null || true
codesign --force --sign - "$BUNDLE/Contents/Frameworks/libEGL.dylib"
codesign --force --sign - "$BUNDLE/Contents/Frameworks/libGLESv2.dylib"
codesign --force --deep --sign - "$BUNDLE"
codesign --verify --deep --strict --verbose=2 "$BUNDLE"

mkdir -p "$APP_OUT_DIR"
if [[ -e "$APP_BUNDLE" ]]; then
  mkdir -p "$HOME/.Trash"
  TS="$(date +%Y%m%d-%H%M%S)"
  TRASH_TARGET="$HOME/.Trash/${APP_NAME}-${TS}.app.old"
  while [[ -e "$TRASH_TARGET" ]]; do
    TS="${TS}_1"
    TRASH_TARGET="$HOME/.Trash/${APP_NAME}-${TS}.app.old"
  done
  echo "[Stage 4] Previous bundle -> Trash (rename back to .app to roll back): $TRASH_TARGET"
  mv "$APP_BUNDLE" "$TRASH_TARGET"
fi
mv "$BUNDLE" "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" >/dev/null 2>&1 || true
date -u +"%Y-%m-%dT%H:%M:%SZ" > "$PROJ/state/checkpoints/04_build_app.done"
echo "[Stage 4] Installed $APP_BUNDLE (engine_tree_sha=${ENG_SHA:0:12})"
