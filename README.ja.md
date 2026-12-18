[English](README.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/chiburu-logo-transparent-white.svg">
  <img src="docs/images/chiburu-logo-transparent-black.svg" alt="Chiburu" width="180">
</picture>

# Chiburu

**キレッキレでさ、キラキラ！**

Chiburu は、Ruby で書いた Rack アプリを WebAssembly（Wasm）に変換し、Cloudflare Workers で動かすためのコンパイラです。ビルド時にアプリを初期化し、リクエストの処理に必要なコードを生成します。Rubyをエッジで輝かせます。

Chiburu の名前は、沖縄の言葉で「頭」を意味する「チブルー」に由来します。

> 開発中です。使える Ruby の機能やビルド方法は変わることがあります。

## できること

- Rack で小さな Web アプリを作る。
- Sinatra で JSON API や ERB を使ったページを書く。
- Cloudflare D1 にデータを保存し、Cloudflare Access の認証情報を Ruby で読む。

## 最初の Rack アプリ

同梱サンプルのビルド結果は、各サンプルの `build/` に出力します。
Linux または Apple Silicon の macOS で、Flakes を有効にした Nix を使います。リポジトリのルートから始めます。

信頼できるアプリと依存ライブラリだけをビルドしてください。[初期化](docs/mruby.ja.md)では、それらの Ruby コードがビルド環境のファイルやネットワークにアクセスできます。

```sh
nix develop
pnpm install --frozen-lockfile
cargo build --release --locked --bin chiburu-analysis

app_dir="$PWD/examples/hello"
APP="$app_dir/app.rb" BUILD_DIR="$app_dir/build" rake static:release
```

`examples/hello/build/static/release/` に `app.wasm` と `app.mjs` ができます。単独で動作する静的 AOT アプリは、標準で [WasmGC を使ってインスタンスを共有](docs/development.ja.md#wasmgc-でのインスタンス共有)します。リクエストごとに独立した状態を確保するので、同じアプリを繰り返し呼び出せます。

Node.js で呼び出してみます。

```sh
node --input-type=module - <<'JS'
import { readFile } from "node:fs/promises";
import { instantiate } from "./examples/hello/build/static/release/app.mjs";

const wasm = await readFile("./examples/hello/build/static/release/app.wasm");
const app = await instantiate(wasm);
const response = await app.call({ REQUEST_METHOD: "GET", PATH_INFO: "/" });
console.log(response.status, new TextDecoder().decode(response.body).trim());
JS
```

`200 Hello, Chiburu!` と表示されます。アプリの入口は [Hello の Ruby ソース](examples/hello/app.rb) で確認できます。

`instantiate(wasm)` は必要に応じて WebAssembly JavaScript String Builtins を有効にします。コンパイル済みのモジュールを渡す場合は、[ホスト文字列のコンパイル設定](docs/development.ja.md#ホスト文字列)を使ってください。

Cloudflare Workers で動かす場合は、[Hello を Cloudflare Workers に配備する](examples/hello/README.ja.md) を参照してください。

## 次に読むもの

| やりたいこと | ガイド |
| --- | --- |
| 自分の Rack アプリをビルドする | [Web アプリの作り方](docs/app.ja.md) |
| Sinatra で JSON を受け取り、D1 に保存する | [記事 API](examples/articles-api/README.ja.md) |
| ERB でページを表示し、Access で投稿を保護する | [Sinatra ブログ](examples/sinatra-blog/README.ja.md) |
| 自分の Worker から D1 を使う | [Cloudflare D1](docs/cloudflare-d1.ja.md) |
| Ruby や Gem の対応範囲を調べる | [Ruby の対応範囲](docs/ruby-compatibility.ja.md) |
| ビルドとリクエスト処理の流れを知る | [アーキテクチャ](docs/architecture.ja.md) |
| 型解析が Wasm に残す処理をどう決めるか知る | [リクエスト処理の型解析](docs/type-analysis.ja.md) |
| 実行する命令が減っても Wasm が大きくなる理由を知る | [最適化で何が減り、何が増えるか](docs/optimization-models.ja.md) |
| Ruby の文字列を Wasm と JavaScript でどう扱うか知る | [Ruby 文字列のアーキテクチャ](docs/strings.ja.md) |
| ライセンスを確認する | [ライセンスと第三者ソフトウェア](docs/notices.ja.md) |
| コンパイラの開発や検証を行う | [開発と検証](docs/development.ja.md) |
