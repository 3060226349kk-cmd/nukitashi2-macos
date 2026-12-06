#!/bin/bash
# Stage official Khronos GLES/EGL headers and extract arm64 ANGLE (Metal backend)
# dylibs from an installed Chromium/Electron app (or ANGLE_LIB_DIR).
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$PROJ/stage/angle"
INC_DIR="$OUT_DIR/include"
LIB_DIR="$OUT_DIR/lib"

mkdir -p "$INC_DIR/KHR" "$INC_DIR/GLES2" "$INC_DIR/GLES3" "$INC_DIR/EGL" "$LIB_DIR"

fetch_header() {
  local url="$1"
  local dst="$2"
  if [[ ! -s "$dst" ]]; then
    curl -fsSL --retry 3 "$url" -o "$dst"
  fi
}

OGL_REG="https://raw.githubusercontent.com/KhronosGroup/OpenGL-Registry/main/api"
EGL_REG="https://raw.githubusercontent.com/KhronosGroup/EGL-Registry/main/api"

fetch_header "$EGL_REG/KHR/khrplatform.h"    "$INC_DIR/KHR/khrplatform.h"
fetch_header "$OGL_REG/GLES2/gl2.h"          "$INC_DIR/GLES2/gl2.h"
fetch_header "$OGL_REG/GLES2/gl2platform.h"  "$INC_DIR/GLES2/gl2platform.h"
fetch_header "$OGL_REG/GLES2/gl2ext.h"       "$INC_DIR/GLES2/gl2ext.h"
fetch_header "$OGL_REG/GLES3/gl3.h"          "$INC_DIR/GLES3/gl3.h"
fetch_header "$OGL_REG/GLES3/gl3platform.h"  "$INC_DIR/GLES3/gl3platform.h"
fetch_header "$EGL_REG/EGL/egl.h"            "$INC_DIR/EGL/egl.h"
fetch_header "$EGL_REG/EGL/eglplatform.h"    "$INC_DIR/EGL/eglplatform.h"
fetch_header "$EGL_REG/EGL/eglext.h"         "$INC_DIR/EGL/eglext.h"

if [[ -z "${ANGLE_LIB_DIR:-}" && "${ANGLE_RESTAGE:-0}" != 1 && -f "$LIB_DIR/libEGL.dylib" && -f "$LIB_DIR/libGLESv2.dylib" ]]; then
  echo "[ANGLE] Keeping staged arm64 ANGLE Metal libraries (set ANGLE_RESTAGE=1 to restage)."
  exit 0
fi

ANGLE_SRC="${ANGLE_LIB_DIR:-}"
if [[ -z "$ANGLE_SRC" ]]; then
  for cand in \
    "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/Current/Libraries" \
    "/Applications/Microsoft Edge.app/Contents/Frameworks/Microsoft Edge Framework.framework/Versions/Current/Libraries" \
    "/Applications/Visual Studio Code.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Libraries" \
    "/Applications/Slack.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Libraries" \
    "/Applications/Discord.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Libraries"
  do
    if [[ -f "$cand/libEGL.dylib" && -f "$cand/libGLESv2.dylib" ]]; then
      if grep -aFq "ANGLE Metal Renderer" "$cand/libGLESv2.dylib"; then
        ANGLE_SRC="$cand"
        break
      fi
    fi
  done
fi

if [[ -z "$ANGLE_SRC" ]]; then
  while IFS= read -r gles_path; do
    cand="$(dirname "$gles_path")"
    if [[ -f "$cand/libEGL.dylib" ]] && grep -aFq "ANGLE Metal Renderer" "$gles_path"; then
      ANGLE_SRC="$cand"
      break
    fi
  done < <({ find /Applications -maxdepth 9 -path '*Framework.framework/Versions/*/Libraries/libGLESv2.dylib' 2>/dev/null | LC_ALL=C sort
             find /Applications -maxdepth 7 -name "libGLESv2.dylib" 2>/dev/null | LC_ALL=C sort; })
fi

if [[ -z "$ANGLE_SRC" ]]; then
  echo "ERROR: Could not find macOS ANGLE Metal libraries (libEGL.dylib / libGLESv2.dylib)." >&2
  echo "Install Google Chrome, Microsoft Edge, or an Electron app in /Applications, or set ANGLE_LIB_DIR." >&2
  exit 1
fi

echo "[ANGLE] Staging arm64 ANGLE Metal libraries from: $ANGLE_SRC"

extract_arm64() {
  local src="$1"
  local dst="$2"
  local name="$3"
  if lipo -info "$src" | grep -q "Non-fat file.*arm64"; then
    cp -f "$src" "$dst"
  else
    lipo -thin arm64 "$src" -output "$dst"
  fi
  chmod 755 "$dst"
  install_name_tool -id "@rpath/$name" "$dst"
  xattr -cr "$dst" 2>/dev/null || true
  codesign --force --sign - "$dst" >/dev/null 2>&1
}

extract_arm64 "$ANGLE_SRC/libEGL.dylib"    "$LIB_DIR/libEGL.dylib"    "libEGL.dylib"
extract_arm64 "$ANGLE_SRC/libGLESv2.dylib" "$LIB_DIR/libGLESv2.dylib" "libGLESv2.dylib"
printf '%s\n' "$ANGLE_SRC" > "$OUT_DIR/SOURCE"
