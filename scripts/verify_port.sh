#!/bin/bash
# Stage 5: probe_macos_port.sh + engine_tree_sha / ctest freshness + arm64 / dylib-leak /
# strict codesign / quarantine gates + automated offscreen --headless-qa refusal &
# Metal boot smoke + BEFORE/AFTER immutability snapshots on GAME_DIR, Application Support & Preferences.
set -euo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"; source "$PROJ/scripts/port.env"
ENG="$PROJ/engine"
CK="$PROJ/state/checkpoints"
QA="$PROJ/state/qa"
GAME_DIR="${GAME_DIR:-$GAME_DIR_DEFAULT}"
APP_BUNDLE="${APP_BUNDLE:-${APP_OUT_DIR:-$HOME/Applications}/$APP_NAME.app}"
APP_SUPPORT="$HOME/Library/Application Support/$SUPPORT_DIR"
PREF_PLIST="$HOME/Library/Preferences/$BUNDLE_ID.plist"
mkdir -p "$CK" "$QA"

SNAP_DIR="$(mktemp -d)"
QA_HOME=""
cleanup_verify() {
  rm -rf "$SNAP_DIR"
  [[ -n "$QA_HOME" ]] && rm -rf "$QA_HOME" || true
}
trap cleanup_verify EXIT

PROJ_REAL="$(cd "$PROJ" && pwd -P)"

snapshot_game_dir() {
  local root="${1%/}"
  [[ -n "$root" ]] || root="/"
  [[ -d "$root" ]] || { echo "__ABSENT__"; return 0; }
  local prune_alt="$root/$(basename "$PROJ")"
  if [[ ! -d "$prune_alt" || "$(cd "$prune_alt" 2>/dev/null && pwd -P)" != "$PROJ_REAL" ]]; then
    prune_alt="$PROJ"
  fi
  find "$root" -path "$PROJ" -prune -o -path "$prune_alt" -prune -o \( -type d -o -type l \) -print | LC_ALL=C sort
  find "$root" -path "$PROJ" -prune -o -path "$prune_alt" -prune -o \( -type f \( -name '*.pfs*' -o -path '*/movie/*.dat' -o -size +50M -o -size 50M \) \) \
    -exec stat -f '%N %z %m' {} + | LC_ALL=C sort
  find "$root" -path "$PROJ" -prune -o -path "$prune_alt" -prune -o \( -type f ! -name '*.pfs*' ! -path '*/movie/*.dat' -size -50M \) \
    -exec shasum -a 256 {} + | LC_ALL=C sort
}

snapshot_support_dir() {
  local root="$1"
  [[ -d "$root" ]] || { echo "__ABSENT__"; return 0; }
  find "$root" \( -type d -o -type l \) -print | LC_ALL=C sort
  find "$root" -type f -exec shasum -a 256 {} + | LC_ALL=C sort
}

snapshot_plist() {
  local p="$1"
  [[ -f "$p" ]] && shasum -a 256 "$p" || echo "__ABSENT__"
}

snapshot_game_dir "$GAME_DIR" > "$SNAP_DIR/game_before.txt"
snapshot_support_dir "$APP_SUPPORT" > "$SNAP_DIR/support_before.txt"
snapshot_plist "$PREF_PLIST" > "$SNAP_DIR/plist_before.txt"

ENG_SHA="$(find "$ENG/src" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
ENG_BASE_TXT="$APP_BUNDLE/Contents/Resources/engine-base.txt"
[[ -f "$ENG_BASE_TXT" ]] || { echo "ERROR: missing $ENG_BASE_TXT" >&2; exit 1; }
grep -Fxq "engine_tree_sha=$ENG_SHA" "$ENG_BASE_TXT" || {
  echo "ERROR: stale bundle engine_tree_sha in $ENG_BASE_TXT (expected $ENG_SHA, got: $(cat "$ENG_BASE_TXT"))" >&2
  exit 1
}
[[ "$(cat "$CK/02_ctest.sha256" 2>/dev/null || true)" == "$ENG_SHA" ]] || {
  echo "ERROR: $CK/02_ctest.sha256 does not match current engine_tree_sha ($ENG_SHA)" >&2
  exit 1
}
[[ "$(cat "$PROJ/stage/build-gles/libartemis_core.a.sha256" 2>/dev/null || true)" == "$ENG_SHA" ]] || {
  echo "ERROR: libartemis_core.a.sha256 does not match current engine_tree_sha ($ENG_SHA)" >&2
  exit 1
}

PROBE="$HOME/.agents/skills/verifying-game-ports/scripts/probe_macos_port.sh"
[[ -x "$PROBE" || -f "$PROBE" ]] || { echo "ERROR: required probe script missing: $PROBE" >&2; exit 1; }
bash "$PROBE" "$APP_BUNDLE" "$GAME_DIR" "$APP_SUPPORT" | tee "$PROJ/state/probe_report.txt"

EXE="$APP_BUNDLE/Contents/MacOS/$EXEC_NAME"
for bin in "$EXE" "$APP_BUNDLE/Contents/Frameworks/"*.dylib; do
  lipo -info "$bin" | grep -q arm64 || { echo "ERROR: non-arm64 $bin" >&2; exit 1; }
  if otool -L "$bin" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/Users/|/tmp/|/var/'; then
    echo "ERROR: path leak in $bin" >&2; exit 1
  fi
done
head -c 2 "$EXE" | grep -q '#!' && { echo "ERROR: executable is a script" >&2; exit 1; }
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
xattr "$APP_BUNDLE" 2>/dev/null | grep -q com.apple.quarantine && { echo "ERROR: quarantine xattr" >&2; exit 1; }
ESC="$(find "$APP_BUNDLE" -type l -exec sh -c 'case "$(readlink "$1")" in /*) echo "$1";; esac' _ {} \;)"
[[ -z "$ESC" ]] || { echo "ERROR: symlink escapes bundle: $ESC" >&2; exit 1; }
for f in "$PROJ/stage/build-gles/libartemis_core.a" "$PROJ/engine/src/host/port_app.mm" "$PROJ/host/port_config.h"; do
  [[ "$f" -ot "$EXE" ]] || { echo "ERROR: stale build: $f newer than $EXE" >&2; exit 1; }
done

# Extract PORT_CFG_HOME_ENV / PORT_HOME_ENV, PORT_GAME_DIR_ENV and stage width from host/port_config.h.
CFG_META="$(python3 - "$PROJ/host/port_config.h" <<'PY'
import re, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    text = re.sub(r"/\*.*?\*/", "", f.read(), flags=re.S)

str_defs = {}
int_defs = {}
for raw in text.splitlines():
    line = re.sub(r"//.*$", "", raw).strip()
    ms = re.match(r'^#\s*define\s+(PORT_[A-Z0-9_]+)\s+"((?:\\.|[^"\\])*)"\s*$', line)
    if ms:
        str_defs[ms.group(1)] = ms.group(2)
        continue
    mi = re.match(r'^#\s*define\s+(PORT_[A-Z0-9_]+)\s+([0-9]+)\s*$', line)
    if mi:
        int_defs[mi.group(1)] = mi.group(2)

home_env = str_defs.get("PORT_CFG_HOME_ENV") or str_defs.get("PORT_HOME_ENV") or ""
game_env = str_defs.get("PORT_CFG_GAME_DIR_ENV") or str_defs.get("PORT_GAME_DIR_ENV") or ""
stage_w = int_defs.get("PORT_CFG_STAGE_W") or int_defs.get("PORT_STAGE_W") or "1600"
if not home_env:
    print("ERROR: PORT_CFG_HOME_ENV / PORT_HOME_ENV not found in port_config.h", file=sys.stderr)
    sys.exit(1)
print(f"{home_env}\t{game_env}\t{stage_w}")
PY
)"
IFS=$'\t' read -r PORT_HOME_ENV_NAME PORT_GAME_DIR_ENV_NAME EXPECTED_STAGE_W <<< "$CFG_META"

# 1) Mutation / Isolation-refusal test: --headless-qa WITHOUT <PORT_HOME_ENV> MUST exit 2.
echo "[Stage 5] Verifying --headless-qa isolation-refusal gate (unset $PORT_HOME_ENV_NAME)..."
refusal_rc=0
env -u "$PORT_HOME_ENV_NAME" "$EXE" --headless-qa --frames 1 > "$QA/headless_unisolated_refusal.log" 2>&1 || refusal_rc=$?
if [[ "$refusal_rc" -ne 2 ]]; then
  cat "$QA/headless_unisolated_refusal.log" >&2 || true
  echo "ERROR: unisolated --headless-qa must refuse with exit code 2, got rc=$refusal_rc" >&2
  exit 1
fi
echo "[Stage 5] Isolation-refusal gate OK (rc=$refusal_rc)."

# 2) Offscreen Metal boot smoke in isolated mktemp QA_HOME.
QA_HOME="$(mktemp -d)"
rm -f "$QA/headless_boot_smoke.png" "$QA/headless_boot_smoke.json"
echo "[Stage 5] Running offscreen ANGLE Metal --headless-qa boot smoke (180 frames)..."
ENV_VARS=("$PORT_HOME_ENV_NAME=$QA_HOME")
[[ -n "$PORT_GAME_DIR_ENV_NAME" ]] && ENV_VARS+=("$PORT_GAME_DIR_ENV_NAME=$GAME_DIR")
env "${ENV_VARS[@]}" "$EXE" --headless-qa --frames 180 \
  --snapshot 179:"$QA/headless_boot_smoke.png" \
  --state-json "$QA/headless_boot_smoke.json" > "$QA/headless_boot_smoke.log" 2>&1
[[ -s "$QA/headless_boot_smoke.png" ]] || { echo "ERROR: headless_boot_smoke.png missing or empty" >&2; exit 1; }
[[ -s "$QA/headless_boot_smoke.json" ]] || { echo "ERROR: headless_boot_smoke.json missing or empty" >&2; exit 1; }
PNG_W="$(sips -g pixelWidth "$QA/headless_boot_smoke.png" 2>/dev/null | awk '/pixelWidth:/{print $2}')"
[[ "$PNG_W" == "$EXPECTED_STAGE_W" ]] || {
  echo "ERROR: headless_boot_smoke.png pixelWidth=${PNG_W:-?} (expected $EXPECTED_STAGE_W)" >&2
  exit 1
}
rm -rf "$QA_HOME"
QA_HOME=""
echo "[Stage 5] Offscreen Metal boot smoke OK (pixelWidth=$PNG_W)."

snapshot_game_dir "$GAME_DIR" > "$SNAP_DIR/game_after.txt"
snapshot_support_dir "$APP_SUPPORT" > "$SNAP_DIR/support_after.txt"
snapshot_plist "$PREF_PLIST" > "$SNAP_DIR/plist_after.txt"

if ! diff -u "$SNAP_DIR/game_before.txt" "$SNAP_DIR/game_after.txt" >&2; then
  echo "ERROR: source GAME_DIR mutated during verification: $GAME_DIR" >&2
  exit 1
fi
if ! diff -u "$SNAP_DIR/support_before.txt" "$SNAP_DIR/support_after.txt" >&2; then
  echo "ERROR: live Application Support mutated during verification: $APP_SUPPORT" >&2
  exit 1
fi
if ! diff -u "$SNAP_DIR/plist_before.txt" "$SNAP_DIR/plist_after.txt" >&2; then
  echo "ERROR: live NSUserDefaults plist mutated during verification: $PREF_PLIST" >&2
  exit 1
fi
echo "[Stage 5] Immutability snapshots verified (GAME_DIR, Application Support & Preferences untouched)."

shasum -a 256 "$EXE" | tee "$QA/build_sha256.txt"
date -u +"%Y-%m-%dT%H:%M:%SZ" > "$CK/05_verify.done"
echo "[Stage 5] All static and headless offscreen Metal verification gates PASSED."
