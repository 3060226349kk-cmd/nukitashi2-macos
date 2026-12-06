# 拔作岛2（NUKITASHI 2）· Mac 原生移植

**简体中文** | [日本語](README.ja.md) | [English](README.en.md)

把 Qruppo《拔作岛2》（日文原名『抜きゲーみたいな島に住んでる貧乳はどうすりゃいいですか？2』，Artemis 引擎）做成在 Apple Silicon 上原生运行的 macOS 应用：arm64 指令，OpenGL ES 经 ANGLE 转到 Metal，音频走 CoreAudio AudioUnit，不经过 Wine、CrossOver 或 Rosetta。

引擎底座来自 [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat)。本仓库在其上完整支持 9 卷 `.pfs` 分卷链、82 个 PC/DX11/移动端着色器转译、RFT3 外字点阵与 TTF 混排、13 段 WMV 影片与 12 段 Theora `.ogv` + `_m.ogv` 灰度遮罩动画解码、PC 原生存档（`BOWX`/`BOWG`/`BOWS` + 孤立 `autosave.dat` 索引桥接）与 `ARCV v2` 读写、离线生成白名单全 CG `saveg.dat` 工具（`host/gen_full_cg_bowg.cpp`），以及原生 Objective-C++/AppKit 外壳。

本仓库**不含任何游戏文件或游戏存档**，请自行购买正版游戏。构建和运行时只原位只读挂载您自己的游戏目录，不会修改原目录。

> 这是非官方移植，与 Qruppo 或任何发行方无关。

## 测试环境

| 项目 | 版本 |
|---|---|
| 机型 | Apple M1 Pro（MacBook Pro 16 英寸） |
| 系统 | macOS 27.2.1（26B131） |
| Xcode | 27.2（27B52），Apple clang 21.0.0 |
| Homebrew（仅构建工具） | cmake 4.5.1、ninja 1.13.2 |

## 已测试的游戏版本

《拔作岛2》（`NUKITASHI 2` v2.0.0，1600×900 舞台，9 卷 `root.pfs` 分卷链，13 段 WMV 影片，12 段 `.ogv` 动画）。

| 文件 | SHA-256 |
|---|---|
| `NUKITASHI2.exe` | `a69c72ae79b1a8f9c4bfdfa57dfc154dea6994afad3c82bf1ec3eb288eb41fd8` |
| `root.pfs` | `4fa75226c7ce83463d826524b3497a440b6550fd93315feb422d9ea795a1191a` |

## 依赖与构建

- 依赖：Xcode（或命令行工具）、`brew install cmake ninja`、`/Applications` 下任一内置 ANGLE 的应用（Chrome/Edge/Electron，或设置 `ANGLE_LIB_DIR`）、首次构建网络下载校验 FFmpeg 7.1.1 与 Khronos 头文件。

```sh
GAME_DIR="/path/to/NUKITASHI 2/game" ./scripts/pipeline.sh
```

- 默认执行 6 阶段可断点续跑流水线并原子安装至 `~/Applications/拔作岛2.app`（旧包移入 `~/.Trash` 留作回滚副本；可用 `APP_OUT_DIR` 自定义输出路径）。
- 如需一键全 CG 解锁包，可使用 `host/gen_full_cg_bowg.cpp` 从您本地正版游戏封包只读生成白名单 `resources/full_cg_unlock.zip`（仅含 `saveg.dat` 的 `g.script` 图鉴项），打包时会自动校验并嵌入。

## 运行

- 首次启动若未在默认路径（`~/Projects/Gal/NUKITASHI 2/game`）找到游戏，会弹出中文面板选择含 `root.pfs` 的游戏目录。
- 存档、设置、自动备份与日志：`~/Library/Application Support/NUKITASHI2/`（`SaveData/`、`Backups/`、`Logs/engine.log`；设置 `NUKITASHI2_HOME` 可隔离测试）。
- 高刷屏（120 Hz ProMotion）默认锁稳 60 FPS；刘海屏全屏避让（`⌃⌘F`）与游戏内全屏/分辨率双向同步；无损 PNG 截图（`⌘S` → `~/Pictures/拔作岛2/`）；标准「编辑」菜单；键位对齐 Qruppo `advkey.def`（`Esc` 与 `Backspace` 独立键码）。

## 致谢与许可证

- [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat)、ANGLE（Google）、FFmpeg、Lua 5.1（PUC-Rio）、stb（Sean Barrett）、bc7decomp（Richard Geldreich, Jr.）
- 许可证：[GPL-3.0-or-later](LICENSE)（第三方组件见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)，不涵盖游戏本身）。
