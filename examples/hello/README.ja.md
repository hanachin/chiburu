[English](README.md)

# Hello を Cloudflare Workers に配備する

このサンプルは Rack アプリを Wasm に変換し、Worker から呼び出します。リクエストに `Hello, Chiburu!` と応答します。

## ビルドする

リポジトリのルートで実行します。

```sh
nix develop
pnpm install --frozen-lockfile
cargo build --release --locked --bin chiburu-analysis
APP="$PWD/examples/hello/app.rb" BUILD_DIR="$PWD/examples/hello/build" rake static:release
```

出力先はルートの `examples/hello/build/static/release/` です。Worker はここから `app.wasm` と `app.mjs` を読み込みます。

## ローカルで確認する

```sh
cd examples/hello
cf dev
```

`http://127.0.0.1:8787/` を開きます。Nix を使わない場合は、`cf` の前に `pnpm exec` を付けます。

## Cloudflare に配備する

`examples/hello` で実行します。Worker 名は `cloudflare.config.ts` で設定します。

```sh
cf deploy --dry-run
cf auth login
cf deploy
```

配備が終わると、`cf deploy` が URL を表示します。
