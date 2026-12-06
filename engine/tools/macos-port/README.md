# macOS port template (artemis-compat)

Per-game project layout (`~/Projects/Gal/<Game>-macOS`):

    scripts/   copies of this folder + port.env (game names, ids, paths)
    host/      port_config.h (consumed by engine/src/host/port_app.mm)
               audit_<game>_assets.cpp (read-only offscreen asset audit)
    engine/    synced copy of artemis-compat (scripts/sync_engine.sh)
    stage/     ffmpeg (static), angle (dylibs), build-gles, build-qa
    state/     checkpoints/*.done, status.json, pipeline.log, qa/

Pipeline: `scripts/pipeline.sh [--from N | --force]`
  00 env  01 ffmpeg  02 ctest  03 ANGLE regressions + asset audit + mutation
  check + silent drive smoke  04 build/sign/install .app  05 probe & gates
