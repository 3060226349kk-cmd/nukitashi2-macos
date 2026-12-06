#!/bin/bash
# Stage 1: Build minimal verified source-only arm64 static FFmpeg
# Zero /opt/homebrew or /usr/local dependencies (--pkg-config=/usr/bin/false --disable-autodetect)
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$PROJ/stage/ffmpeg"
STAMP="$PROJ/state/checkpoints/01_ffmpeg.done"
mkdir -p "$PROJ/state/checkpoints" "$PROJ/stage"

if [[ -f "$STAMP" && -f "$OUT_DIR/lib/libavcodec.a" && -f "$OUT_DIR/lib/libavformat.a" && -f "$OUT_DIR/lib/libswscale.a" && -f "$OUT_DIR/lib/libswresample.a" && -f "$OUT_DIR/lib/libavutil.a" ]] \
   && { nm -g "$OUT_DIR/lib/libavcodec.a" 2>/dev/null || true; } | grep -Eq ' [TSDC] _ff_h264_decoder$' \
   && { nm -g "$OUT_DIR/lib/libavcodec.a" 2>/dev/null || true; } | grep -Eq ' T _ff_aom_uninit_film_grain_params$'; then
  echo "[Stage 1] Static FFmpeg (with H.264) already built and verified at $OUT_DIR (checkpoint hit)."
  exit 0
fi

FFMPEG_VER="7.1.1"
FFMPEG_SHA256="733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1"
TARBALL_CACHE="$PROJ/stage/ffmpeg-${FFMPEG_VER}.tar.xz"

if [[ ! -f "$TARBALL_CACHE" ]]; then
  echo "[Stage 1] Downloading official ffmpeg-${FFMPEG_VER}.tar.xz..."
  curl -fL --retry 3 --connect-timeout 20 \
    "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VER}.tar.xz" \
    -o "$TARBALL_CACHE.part"
  mv "$TARBALL_CACHE.part" "$TARBALL_CACHE"
fi

echo "[Stage 1] Verifying SHA256 of ffmpeg-${FFMPEG_VER}.tar.xz..."
ACTUAL_SHA="$(shasum -a 256 "$TARBALL_CACHE" | awk '{print $1}')"
if [[ "$ACTUAL_SHA" != "$FFMPEG_SHA256" ]]; then
  echo "ERROR: SHA256 mismatch for $TARBALL_CACHE: got $ACTUAL_SHA, expected $FFMPEG_SHA256" >&2
  rm -f "$TARBALL_CACHE"
  exit 1
fi

WORK="$(mktemp -d)"
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "[Stage 1] Extracting and configuring minimal arm64 static FFmpeg in temporary workspace..."
tar -xf "$TARBALL_CACHE" -C "$WORK"
SRC="$WORK/ffmpeg-${FFMPEG_VER}"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
CC_BIN="$(xcrun --sdk macosx -f clang)"
CXX_BIN="$(xcrun --sdk macosx -f clang++)"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

(
  export SDKROOT="$SDK_PATH"
  cd "$SRC"
  ./configure \
    --prefix="$OUT_DIR" \
    --arch=arm64 \
    --target-os=darwin \
    --cc="$CC_BIN" \
    --cxx="$CXX_BIN" \
    --host-cc=/usr/bin/clang \
    --extra-cflags="-arch arm64 -mmacosx-version-min=14.0 -isysroot $SDK_PATH -O3" \
    --extra-ldflags="-arch arm64 -mmacosx-version-min=14.0 -isysroot $SDK_PATH" \
    --pkg-config=/usr/bin/false \
    --disable-everything \
    --disable-programs \
    --disable-doc \
    --disable-network \
    --disable-autodetect \
    --enable-zlib \
    --enable-static \
    --disable-shared \
    --enable-pic \
    --enable-avformat \
    --enable-avcodec \
    --enable-avutil \
    --enable-swresample \
    --enable-swscale \
    --enable-protocol=file \
    --enable-demuxer=asf,ogg,mov,avi,matroska \
    --enable-decoder=wmv1,wmv2,wmv3,vc1,wmav1,wmav2,wmalossless,wmapro,theora,vorbis,opus,vp8,vp9,mpeg4,h264,aac,mp3,pcm_s16le \
    --enable-parser=vc1,vorbis,opus,vp8,vp9,mpeg4video,h264,hevc,aac,mpegaudio
  make -j"$JOBS"
  make install
)

rm -f "$TARBALL_CACHE"

for lib in libavformat.a libavcodec.a libavutil.a libswresample.a libswscale.a; do
  [[ -f "$OUT_DIR/lib/$lib" ]] || { echo "ERROR: Missing $OUT_DIR/lib/$lib" >&2; exit 1; }
  lipo -info "$OUT_DIR/lib/$lib" | grep -q "arm64" || { echo "ERROR: $lib not arm64" >&2; exit 1; }
done
{ nm -g "$OUT_DIR/lib/libavcodec.a" 2>/dev/null || true; } | grep -Eq ' [TSDC] _ff_h264_decoder$' || {
  echo "ERROR: libavcodec.a missing _ff_h264_decoder" >&2; exit 1;
}
{ nm -g "$OUT_DIR/lib/libavcodec.a" 2>/dev/null || true; } | grep -Eq ' T _ff_aom_uninit_film_grain_params$' || {
  echo "ERROR: libavcodec.a missing defined _ff_aom_uninit_film_grain_params" >&2; exit 1;
}

date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP"
echo "[Stage 1] Minimal static arm64 FFmpeg built successfully at $OUT_DIR."
