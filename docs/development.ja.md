[English](development.md)

# 開発と検証

Chiburu 本体を変更するときの手順です。アプリのビルド手順は [Web アプリの作り方](app.ja.md) にあります。

## 回帰試験を実行する

リポジトリのルートから実行します。

```sh
nix develop .#validation
pnpm install --frozen-lockfile
rake check:regressions
```

このタスクは Ruby の基本機能、Rack の入出力、JSON、Cloudflare D1 と Access などを確認します。個別のタスクは `rake -T check` で確認できます。

ソースからのビルドには CRuby 4.0 の実験的機能 `Ruby::Box` を使います。Nix の開発環境では `RUBY_BOX=1` が設定されます。Ruby から直接コンパイラを呼ぶ場合も、プロセスの起動前に設定してください。

| 確認したい動作 | タスク |
| --- | --- |
| ファイルの読み込み、初期化、IR への変換 | `rake check:file_bodies check:native_rite` |
| 動的に定義したメソッドの Wasm と CRuby での動作 | `rake check:core` |
| C 拡張と Wasm 互換実装 | `rake check:extension_adapters` |
| Wasm の最適化と分岐の合流 | `rake check:optimizer` |
| Articles API と Sinatra ブログのリリースビルドと HTTP 応答 | `rake check:box_sinatra` |

`check:box_sinatra` は `check:regressions` とは別に実行します。

## ビルドの途中を確認する

ビルドへの入力と各工程の出力は [アーキテクチャ](architecture.ja.md#ビルドの流れ) で確認できます。

| コマンド | 確認できるファイル |
| --- | --- |
| `rake app:prepare` | `BUILD_DIR/app-prepare/manifest.json`。ERB などの前処理で作ったファイルの一覧。 |
| `rake prepare` | `BUILD_DIR/prepared.json`。初期化した状態と解析に渡す入力。 |
| `rake static:release` | `BUILD_DIR/static/release/`。配布する Wasm と JavaScript。 |

各コマンドに `APP` と `BUILD_DIR` を指定します。[Ruby コンパイラのソース配置](ruby-compiler-layout.ja.md)

## ホスト文字列

Ruby と JavaScript の間で文字列を渡すとき、対応する処理はリクエスト内の JavaScript 文字列を参照できます。バイト列が必要な処理では変換します。D1 の BLOB はバイト列で扱います。
