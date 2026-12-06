#!/bin/bash
# Stage 2: headless ctest suite (Apple audio + static FFmpeg) + layering invariants + engine_tree_sha stamp.
# Stage 3: ANGLE Metal core build, offscreen GLES regressions, read-only real-asset
#          audit (+ clean-exit mutation check), silent windowless `artc drive` boot smoke
#          (NULL audio, isolated save copy, + mutation check).
set -euo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"; source "$PROJ/scripts/port.env"
ENG="$PROJ/engine"; FFMPEG_DIR="$PROJ/stage/ffmpeg"; ANGLE_DIR="$PROJ/stage/angle"
GAME_DIR="${GAME_DIR:-$GAME_DIR_DEFAULT}"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
CK="$PROJ/state/checkpoints"; QA="$PROJ/state/qa"; mkdir -p "$CK" "$QA"
FFMPEG_LIBS="$FFMPEG_DIR/lib/libavformat.a;$FFMPEG_DIR/lib/libavcodec.a;$FFMPEG_DIR/lib/libswresample.a;$FFMPEG_DIR/lib/libswscale.a;$FFMPEG_DIR/lib/libavutil.a;-lz"
COMMON=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
        -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 "-DCMAKE_OSX_SYSROOT=$SDK_PATH")
FF_ARGS=(-DARTC_ENABLE_FFMPEG=ON -DFFMPEG_FOUND=ON "-DFFMPEG_INCLUDE_DIRS=$FFMPEG_DIR/include" "-DFFMPEG_LIBRARIES=$FFMPEG_LIBS")

ENG_SHA="$(find "$ENG/src" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"

if grep -rn '#include "script/' "$ENG/src/render/" >/dev/null 2>&1; then echo "ERROR: render/ includes script/" >&2; exit 1; fi
if grep -rn '#include "render/' "$ENG/src/script/"*.h >/dev/null 2>&1; then echo "ERROR: script/*.h includes render/" >&2; exit 1; fi

# ---- Stage 2 ----------------------------------------------------------------
if [[ "${SKIP_TESTS:-0}" == 1 ]]; then
  echo "[Stage 2] SKIP_TESTS=1"
elif [[ ! -f "$CK/02_ctest.done" || "$(cat "$CK/02_ctest.sha256" 2>/dev/null || true)" != "$ENG_SHA" ]]; then
  rm -f "$CK/02_ctest.done"
  TB="$PROJ/stage/build-ctest"; rm -rf "$TB"
  cmake -S "$ENG" -B "$TB" "${COMMON[@]}" -DARTC_BUILD_TESTS=ON -DARTC_BUILD_MAC_HOST=OFF -DARTC_AUDIO_BACKEND=APPLE "${FF_ARGS[@]}" >/dev/null
  cmake --build "$TB" -j"$JOBS"
  ctest --test-dir "$TB" --output-on-failure -j4 | tee "$QA/ctest.log"
  rm -rf "$TB"
  printf '%s\n' "$ENG_SHA" > "$CK/02_ctest.sha256"
  date -u +"%Y-%m-%dT%H:%M:%SZ" > "$CK/02_ctest.done"
  echo "[Stage 2] ctest PASSED (engine_tree_sha=${ENG_SHA:0:12})."
else
  echo "[Stage 2] checkpoint hit (engine_tree_sha=${ENG_SHA:0:12})."
fi

# ---- Stage 3 ----------------------------------------------------------------
GLES_BUILD="$PROJ/stage/build-gles"
if [[ -f "$CK/03_angle_audit.done" && -f "$GLES_BUILD/libartemis_core.a" && "$(cat "$GLES_BUILD/libartemis_core.a.sha256" 2>/dev/null || true)" == "$ENG_SHA" ]]; then
  echo "[Stage 3] checkpoint hit (engine_tree_sha=${ENG_SHA:0:12})."
  exit 0
fi
rm -f "$CK/03_angle_audit.done"

WRAP="$PROJ/stage/cmake-gles-wrap"; mkdir -p "$WRAP"
cat > "$WRAP/CMakeLists.txt" <<CM
cmake_minimum_required(VERSION 3.16)
project(port_gles_stage C CXX OBJCXX)
add_library(staged_angle INTERFACE)
target_include_directories(staged_angle INTERFACE "$ANGLE_DIR/include")
target_link_libraries(staged_angle INTERFACE "$ANGLE_DIR/lib/libGLESv2.dylib" "$ANGLE_DIR/lib/libEGL.dylib")
set(ARTC_GRAPHICS_BACKEND "GLES" CACHE STRING "" FORCE)
set(ARTC_AUDIO_BACKEND "APPLE" CACHE STRING "" FORCE)
set(ARTC_GLES_TARGET "staged_angle" CACHE STRING "" FORCE)
set(ARTC_BUILD_TESTS ON CACHE BOOL "" FORCE)
set(ARTC_TEST_GLES ON CACHE BOOL "" FORCE)
set(ARTC_BUILD_CLI OFF CACHE BOOL "" FORCE)
set(ARTC_BUILD_MAC_HOST OFF CACHE BOOL "" FORCE)
set(ARTC_ENABLE_FFMPEG ON CACHE BOOL "" FORCE)
set(FFMPEG_FOUND ON CACHE BOOL "" FORCE)
set(FFMPEG_INCLUDE_DIRS "$FFMPEG_DIR/include" CACHE STRING "" FORCE)
set(FFMPEG_LIBRARIES "$FFMPEG_LIBS" CACHE STRING "" FORCE)
add_subdirectory("$ENG" engine_build)
CM
rm -rf "$GLES_BUILD"
cmake -S "$WRAP" -B "$GLES_BUILD" "${COMMON[@]}" "-DCMAKE_BUILD_RPATH=$ANGLE_DIR/lib" >/dev/null
TARGETS=(artemis_core lua51)
[[ "${SKIP_TESTS:-0}" == 1 ]] || TARGETS+=(compositor_regressions font_style_regressions rft_and_message_regressions)
cmake --build "$GLES_BUILD" --target "${TARGETS[@]}" -j"$JOBS"
cp -f "$GLES_BUILD/engine_build/libartemis_core.a" "$GLES_BUILD/libartemis_core.a"
cp -f "$GLES_BUILD/engine_build/liblua51.a" "$GLES_BUILD/liblua51.a"
printf '%s\n' "$ENG_SHA" > "$GLES_BUILD/libartemis_core.a.sha256"

if [[ "${SKIP_TESTS:-0}" != 1 ]]; then
  for t in font_style_regressions compositor_regressions rft_and_message_regressions; do
    echo "[Stage 3] ANGLE Metal offscreen: $t"
    ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" "$GLES_BUILD/engine_build/tests/$t" > "$QA/$t.log" 2>&1 \
      || { tail -20 "$QA/$t.log"; echo "ERROR: $t failed" >&2; exit 1; }
    tail -1 "$QA/$t.log"
  done

  # -- real-asset audit (read-only) + crash-free mutation check
  AUDIT_BIN="$GLES_BUILD/audit_assets"
  xcrun --sdk macosx clang++ -std=c++17 -O2 -Wall -Wextra -Werror -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK_PATH" \
    -DARTC_HAS_GLES=1 -DARTC_HAS_FFMPEG=1 -DARTC_AUDIO_APPLE=1 \
    -I "$ENG/src" -I "$ENG/src/render" -I "$ENG/third_party" -I "$ANGLE_DIR/include" -I "$FFMPEG_DIR/include" \
    "$PROJ/$AUDIT_SRC" "$GLES_BUILD/libartemis_core.a" "$GLES_BUILD/liblua51.a" \
    "$FFMPEG_DIR/lib/libavformat.a" "$FFMPEG_DIR/lib/libavcodec.a" "$FFMPEG_DIR/lib/libswresample.a" \
    "$FFMPEG_DIR/lib/libswscale.a" "$FFMPEG_DIR/lib/libavutil.a" \
    -L "$ANGLE_DIR/lib" -lGLESv2 -lEGL -Xlinker -rpath -Xlinker "$ANGLE_DIR/lib" -lz \
    -framework Foundation -framework CoreAudio -framework AudioToolbox -framework AVFoundation -o "$AUDIT_BIN"
  echo "[Stage 3] Real-asset audit on $GAME_DIR (read-only)..."
  ANGLE_DEFAULT_PLATFORM=metal "$AUDIT_BIN" "$GAME_DIR" 2>&1 | tee "$QA/audit.log"
  [[ ${PIPESTATUS[0]} -eq 0 ]] || { echo "ERROR: asset audit failed" >&2; exit 1; }

  # Mutation: a symlink farm missing one pack volume must make the audit FAIL cleanly (1 <= rc < 128, never crash).
  MUT="$(mktemp -d)"
  PROJ_REAL="$(cd "$PROJ" && pwd -P)"
  PROJ_BASE="$(basename "$PROJ")"
  for f in "$GAME_DIR"/*; do
    [[ -e "$f" || -L "$f" ]] || continue
    if [[ "$(basename "$f")" == "$PROJ_BASE" && -d "$f" && "$(cd "$f" 2>/dev/null && pwd -P)" == "$PROJ_REAL" ]]; then
      continue
    fi
    ln -s "$f" "$MUT/$(basename "$f")"
  done
  VICTIM="$(ls "$MUT" | grep -E "^${PACK_NAME//./\\.}\.[0-9]{3}$" | head -1 || true)"
  [[ -n "$VICTIM" ]] || VICTIM="$PACK_NAME"
  rm -f "$MUT/$VICTIM"
  rc=0
  ANGLE_DEFAULT_PLATFORM=metal "$AUDIT_BIN" "$MUT" > "$QA/audit_mutation.log" 2>&1 || rc=$?
  rm -rf "$MUT"
  if (( rc < 1 || rc >= 128 )); then
    cat "$QA/audit_mutation.log" >&2 || true
    echo "ERROR: mutation check: expected clean failure (1 <= rc < 128) without $VICTIM, got rc=$rc" >&2
    exit 1
  fi
  if ! grep -q "AUDIT FAIL" "$QA/audit_mutation.log"; then
    cat "$QA/audit_mutation.log" >&2 || true
    echo "ERROR: mutation check: missing 'AUDIT FAIL' diagnostic in $QA/audit_mutation.log (rc=$rc)" >&2
    exit 1
  fi
  echo "[Stage 3] Mutation check OK: audit FAILS cleanly (rc=$rc) without $VICTIM ($(grep -m1 'AUDIT FAIL' "$QA/audit_mutation.log"))."
  rm -f "$AUDIT_BIN"

  # -- silent windowless boot smoke: NULL audio, host compositor, isolated save copy
  QB="$PROJ/stage/build-qa"
  cmake -S "$ENG" -B "$QB" "${COMMON[@]}" -DARTC_BUILD_CLI=ON -DARTC_BUILD_TESTS=OFF -DARTC_BUILD_MAC_HOST=OFF -DARTC_AUDIO_BACKEND=NULL "${FF_ARGS[@]}" >/dev/null
  cmake --build "$QB" --target artc -j"$JOBS" >/dev/null
  REAL_SAVE="$HOME/Library/Application Support/$SUPPORT_DIR/$SAVE_SUBDIR"
  SB="$(mktemp -d)"; [[ -d "$REAL_SAVE" ]] && cp "$REAL_SAVE"/* "$SB/" 2>/dev/null || true
  BEFORE="$( [[ -d "$REAL_SAVE" ]] && (cd "$REAL_SAVE" && shasum -a 256 * 2>/dev/null) || true)"
  for J in title prologue; do
    echo "[Stage 3] Silent drive smoke (--journey $J)..."
    if ! ARTC_SAVE_DIR="$SB" "$QB/artc" drive "$GAME_DIR/$PACK_NAME" --os windows --journey "$J" > "$QA/drive_$J.log" 2>&1; then
      grep -E "ERROR|assert" "$QA/drive_$J.log" | head -20; echo "ERROR: drive smoke ($J) failed" >&2; exit 1
    fi
    grep -E "drive: end" "$QA/drive_$J.log"
  done
  drive_rc=0
  ARTC_SAVE_DIR="$SB" "$QB/artc" drive "$GAME_DIR/$PACK_NAME" --os windows --frames 60 --assert "__artc_mutation_never_reached__" > "$QA/drive_mutation.log" 2>&1 || drive_rc=$?
  if (( drive_rc < 1 || drive_rc >= 128 )); then
    echo "ERROR: mutation check: drive harness expected clean failure (1 <= rc < 128), got rc=$drive_rc" >&2
    exit 1
  fi
  echo "[Stage 3] Mutation check OK: drive harness FAILS cleanly (rc=$drive_rc) on an unreachable assert."
  AFTER="$( [[ -d "$REAL_SAVE" ]] && (cd "$REAL_SAVE" && shasum -a 256 * 2>/dev/null) || true)"
  [[ "$BEFORE" == "$AFTER" ]] || { echo "ERROR: real save directory changed during QA!" >&2; exit 1; }
  echo "[Stage 3] Real saves untouched ($(echo "$BEFORE" | grep -c . || true) files hashed)."
  rm -rf "$SB" "$GLES_BUILD/engine_build/tests"
fi
date -u +"%Y-%m-%dT%H:%M:%SZ" > "$CK/03_angle_audit.done"
echo "[Stage 3] PASSED (engine_tree_sha=${ENG_SHA:0:12})."
