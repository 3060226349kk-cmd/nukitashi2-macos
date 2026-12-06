#!/bin/bash
# Sync the shared artemis-compat base into engine/ (the build never reads
# _shared directly, so each port stays reproducible on its own).
set -euo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ARTC_BASE:-$HOME/Projects/Gal/_shared/artemis-compat}"
DST="$PROJ/engine"
[[ -d "$SRC/src" ]] || { echo "ERROR: base not found: $SRC" >&2; exit 1; }
mkdir -p "$DST"
rsync -a --delete --exclude=.DS_Store \
  --include='/src/***' --include='/tests/***' --include='/third_party/***' --include='/cmake/***' --include='/tools/***' \
  --include='/CMakeLists.txt' --include='/LICENSE' --include='/THIRD_PARTY_NOTICES.md' \
  --include='/AGENT.md' --include='/AGENTS.md' --include='/BASE_COMMIT' --exclude='*' \
  "$SRC/" "$DST/"
COMMIT="$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)"
DIRTY="$(git -C "$SRC" status --porcelain -- src tests 2>/dev/null | wc -l | tr -d ' ')"
printf '%s%s\n' "$COMMIT" "$([[ "$DIRTY" != 0 ]] && echo "+dirty")" > "$DST/BASE_COMMIT"
echo "[sync] engine <- $SRC @ $(cat "$DST/BASE_COMMIT")"
