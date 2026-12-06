# 抜きゲーみたいな島に住んでる貧乳はどうすりゃいいですか？2（NUKITASHI 2）· Mac ネイティブ移植

[简体中文](README.md) | **日本語** | [English](README.en.md)

Qruppo『抜きゲーみたいな島に住んでる貧乳はどうすりゃいいですか？2』（NUKITASHI 2、Artemis Engine）の Apple Silicon（arm64 + ANGLE Metal）ネイティブ macOS 移植です。Wine・CrossOver・Rosetta は不要です。

このリポジトリには**ゲームファイル・セーブデータは一切含まれていません**。正規版をご自身で購入のうえご利用ください。

> 非公式の移植です。Qruppo および各販売元とは関係ありません。

## テスト環境 & 対象版

- Apple M1 Pro / macOS 27.2.1 / Xcode 27.2
- 『NUKITASHI 2』v2.0.0（1600×900、9 巻 `root.pfs`、WMV 13 本、`.ogv` 12 本）：
  - `NUKITASHI2.exe`: `a69c72ae79b1a8f9c4bfdfa57dfc154dea6994afad3c82bf1ec3eb288eb41fd8`
  - `root.pfs`: `4fa75226c7ce83463d826524b3497a440b6550fd93315feb422d9ea795a1191a`

## ビルド & 実行

```sh
GAME_DIR="/path/to/NUKITASHI 2/game" ./scripts/pipeline.sh
```

- `~/Applications/拔作岛2.app` をアトミック署名インストール（既存アプリは `~/.Trash` へ退避）。
- セーブ・設定・バックアップ・ログ：`~/Library/Application Support/NUKITASHI2/`（`NUKITASHI2_HOME` で分離可能）。

## ライセンス

[GPL-3.0-or-later](LICENSE)（[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 参照、ゲーム本体は対象外）。
