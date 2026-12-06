# NUKITASHI 2 · Native macOS Port

[简体中文](README.md) | [日本語](README.ja.md) | **English**

A native Apple Silicon macOS port of Qruppo's *NUKITASHI 2* (*抜きゲーみたいな島に住んでる貧乳はどうすりゃいいですか？2* / *拔作岛2*, Artemis Engine): native `arm64` code, OpenGL ES via ANGLE Metal, and CoreAudio AudioUnit — no Wine, CrossOver, or Rosetta.

Built on [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat), supporting the full 9-volume `root.pfs` chain, 82 PC/DX11/mobile shaders, RFT3 gaiji bitmap + TTF mixed text, 13 WMV movies, 12 Theora `.ogv` + `_m.ogv` alpha masks (2,040 frames), native PC (`BOWX`/`BOWG`/`BOWS` + orphan `autosave.dat` bridging) & `ARCV v2` saves, local whitelist Full-CG generator (`host/gen_full_cg_bowg.cpp`), and a native Objective-C++/AppKit macOS shell.

This repository **contains no game files or saves**. Building and running only read your own game folder in place.

> Unofficial port, not affiliated with Qruppo.

## Tested edition

*NUKITASHI 2* v2.0.0 (`1600×900`, 9 `.pfs` volumes, tested on Apple M1 Pro / macOS 27.2.1 / Xcode 27.2):

| File | SHA-256 |
|---|---|
| `NUKITASHI2.exe` | `a69c72ae79b1a8f9c4bfdfa57dfc154dea6994afad3c82bf1ec3eb288eb41fd8` |
| `root.pfs` | `4fa75226c7ce83463d826524b3497a440b6550fd93315feb422d9ea795a1191a` |

## Building & Running

```sh
GAME_DIR="/path/to/NUKITASHI 2/game" ./scripts/pipeline.sh
```

- Installs `~/Applications/拔作岛2.app` (moving any previous copy to `~/.Trash`). Override with `APP_OUT_DIR`.
- Saves, backups, and logs live under `~/Library/Application Support/NUKITASHI2/` (`NUKITASHI2_HOME` for isolated testing).
- Default 60 fps pacing on ProMotion displays, notch-safe fullscreen (`⌃⌘F`), lossless PNG screenshots (`⌘S`), standard Edit menu, and Qruppo `advkey.def` key bindings.

## License

[GPL-3.0-or-later](LICENSE). Third-party notices in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Does not cover the game itself.
