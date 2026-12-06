#!/bin/bash
# Stage 0: toolchain, ANGLE Metal dylibs, probe script, config parity and read-only game directory checks.
set -euo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"; source "$PROJ/scripts/port.env"
ENG="$PROJ/engine"
GAME_DIR="${GAME_DIR:-$GAME_DIR_DEFAULT}"
PROBE="$HOME/.agents/skills/verifying-game-ports/scripts/probe_macos_port.sh"
mkdir -p "$PROJ/state/checkpoints"

command -v xcrun >/dev/null && xcrun --sdk macosx --show-sdk-path >/dev/null
for t in cmake ninja python3 rsync shasum codesign sips lipo otool; do
  command -v "$t" >/dev/null || { echo "ERROR: missing $t" >&2; exit 1; }
done
[[ "$(uname -m)" == arm64 ]] || { echo "ERROR: arm64 host required" >&2; exit 1; }
[[ -x "$PROBE" || -f "$PROBE" ]] || { echo "ERROR: missing verification probe: $PROBE" >&2; exit 1; }
[[ -f "$PROJ/host/port_config.h" ]] || { echo "ERROR: missing $PROJ/host/port_config.h" >&2; exit 1; }
[[ -f "$ENG/CMakeLists.txt" ]] || "$PROJ/scripts/sync_engine.sh"
[[ -f "$PROJ/stage/angle/lib/libGLESv2.dylib" && -f "$PROJ/stage/angle/lib/libEGL.dylib" ]] || "$PROJ/scripts/stage_angle.sh"
[[ -r "$GAME_DIR/$PACK_NAME" ]] || { echo "ERROR: $GAME_DIR/$PACK_NAME not readable" >&2; exit 1; }
PROJ_REAL="$(cd "$PROJ" && pwd -P)"
GAME_ROOT="${GAME_DIR%/}"
[[ -n "$GAME_ROOT" ]] || GAME_ROOT="/"
PRUNE_ALT="$GAME_ROOT/$(basename "$PROJ")"
if [[ ! -d "$PRUNE_ALT" || "$(cd "$PRUNE_ALT" 2>/dev/null && pwd -P)" != "$PROJ_REAL" ]]; then
  PRUNE_ALT="$PROJ"
fi
BAD="$(find "$GAME_ROOT" \( -path "$PROJ" -o -path "$PRUNE_ALT" \) -prune -o ! -perm -u+r -print 2>/dev/null | head -5 || true)"
if [[ -n "$BAD" ]]; then
  echo "ERROR: unreadable files in game dir; fix with: sudo chmod -R u+r \"$GAME_DIR\"" >&2
  echo "$BAD" >&2
  exit 1
fi

ENG_SHA="$(find "$ENG/src" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
date -u +"%Y-%m-%dT%H:%M:%SZ" > "$PROJ/state/checkpoints/00_env.done"
echo "[Stage 0] Environment OK (engine base $(cat "$ENG/BASE_COMMIT" 2>/dev/null || echo '?'), tree_sha=${ENG_SHA:0:12})."
