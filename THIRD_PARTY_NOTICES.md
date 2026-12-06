# 第三方组件与版权说明 / Third-Party Notices

本仓库发布的移植代码采用 [GPL-3.0-or-later](LICENSE) 许可证，与上游 [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat) 一致。

本许可证**不涵盖《拔作岛2》（抜きゲーみたいな島に住んでる貧乳はどうすりゃいいですか？2 / NUKITASHI 2）游戏本身**及其剧本、图像、音频、视频、字体或存档，也不代表原开发商（Qruppo）或任何发行方的授权与背书。本仓库不分发任何受版权保护的游戏资源。

## 仓库内置源码组件

- **SIRENA-Core/artemis-compat**（`engine/`）：GPL-3.0，见 `engine/LICENSE`。
- **Lua 5.1.5**（`engine/third_party/lua-5.1.5/`）：MIT 许可证，Copyright (C) 1994–2012 Lua.org, PUC-Rio。
- **stb_vorbis / stb_image / stb_truetype**（`engine/third_party/stb_vorbis/`、`engine/src/render/stb_*.h`）：Public Domain / MIT 双许可，作者 Sean Barrett。
- **bc7decomp**（`engine/src/render/bc7decomp.{h,cpp}`）：MIT / Public Domain 双许可，作者 Richard Geldreich, Jr.。

## 构建期外部组件（本仓库不分发二进制）

- **FFmpeg 7.1.1**：构建脚本在本地从 `https://ffmpeg.org/releases/ffmpeg-7.1.1.tar.xz` 下载并校验 SHA-256，仅启用无 GPL 外部依赖的最小解码器子集静态编译，按 LGPL-2.1+ 条款使用。
- **ANGLE（Google）**：构建脚本从用户本机已安装的 Google Chrome、Microsoft Edge 或 Electron 应用中提取 `arm64` 版的 `libEGL.dylib` 与 `libGLESv2.dylib`（BSD 许可证）。
- **Khronos OpenGL ES / EGL 头文件**：构建期从 Khronos 官方注册表获取（Apache-2.0 / MIT）。
