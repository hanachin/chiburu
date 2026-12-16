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

[Ruby 文字列のアーキテクチャ](strings.ja.md) では、JS 参照と Wasm のバイト列の使い分け、妥当性の検査、HTTP 応答までの流れを説明します。内部インターフェース `chiburu:text/v2` を使う `app.wasm` と `app.mjs` は、同じビルドのものを一緒に配布してください。

生成された `app.mjs` の `instantiate(bytes)` は、必要な WebAssembly JavaScript String Builtins と文字列定数を有効にします。自分で Wasm モジュールをコンパイルして再利用する場合は、コンパイル時に両方を指定します。

```js
const module = await WebAssembly.compile(bytes, {
  builtins: ["js-string"],
  importedStringConstants: "wasm:js/string-constants",
});
const app = await instantiate(module);
```

Cloudflare Workers で Wasm を ES モジュールとして読み込む場合は、[サンプルの設定](../examples/hello/cloudflare.config.ts)と同じく `wasm_esm_integration_builtins` を有効にします。対応していない環境向けには、ビルド時に `CHIBURU_JS_STRINGS=0` を指定すると文字列をバイト列だけで扱えます。

`rake check:host_strings` は JS 参照を有効にした場合とバイト列だけを使った場合の結果を CRuby と比較します。参照を使う構成では、バイト列への書き出しがどの操作で起きたかも検証します。
