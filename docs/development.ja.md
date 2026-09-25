[English](development.md)

# 開発手順

Chiburuは、RubyからWorker用WasmまたはLinux/macOS CLIを生成します。ビルドはアプリを解析し、必要なVM機能とHost処理だけを成果物へ入れます。

## 必要なツール

Chiburuのビルドには次を使います。

- Ruby 4.0.7
- Bundler 4.0.21
- Rake
- mrbc 4.0
- Rustと`wasm32-unknown-unknown`
- Binaryen 108の`wasm-opt`
- libm 0.2.16
- Node.js 24とpnpm

`flake.nix`はこれらの開発環境を定義します。

```sh
nix flake lock
nix develop
pnpm install --frozen-lockfile
rake doctor
```

## ビルド

最終の`app/app.wasm`は、フォーカス済みの`.build/app-final.wasm`にBinaryen 108の`wasm-opt`を適用して生成する。設定は`-Oz --converge`を基本とし、Chiburuが使うWasm機能を明示してdebug情報とproducer情報を除く。`WASM_OPT`で実行ファイルを指定できる。最適化前後のサイズとオプションは`results/build.json`に記録する。

```sh
rake build
```

主な出力:

| ファイル | 内容 |
|---|---|
| `app/app.mrb` | 配備するRITE |
| `app/app.wasm` | アプリ専用VM |
| `results/build.json` | サイズ、focus結果、入力情報 |

`app.rb`が無い場合、最初のビルドで`app/template.rb`から作成します。既存の`app.rb`は上書きしません。

## ローカル実行

Node.js adapter:

```sh
rake build
rake dev
```

Cloudflare Workers:

```sh
rake build
pnpm exec wrangler dev
```

## 配備

```sh
rake build
pnpm exec wrangler deploy
```

`worker.mjs`は`app/app.wasm`を`WebAssembly.Module`として、`app/app.mrb`をData moduleとして読み込みます。

Node.jsとpnpmは`flake.nix`で選びます。pnpm、Wrangler、`oniguruma-to-es`は`package.json`と`pnpm-lock.yaml`で固定します。Nix利用時はローカルで`flake.lock`を生成してください。Wranglerは`pnpm exec wrangler dev`と`pnpm exec wrangler deploy`で実行し、`npx`による都度取得は使いません。

`Gemfile`を変更した場合はBundler 4.0.21でRuby側の入力を更新します。

```sh
bundle lock --add-checksums
bundix --lock
```

`mrbc`にはNixpkgsのmruby 4.0.0パッケージを使います。参照用`mruby`は同じ
パッケージからUTF-8文字列を有効にした派生です。mruby専用の`gemset.nix`は
不要です。NixpkgsはmacOSでこのパッケージをbroken指定しているため、macOS
ではテストを無効にしてビルドします。

## focusの設定

| 設定 | 用途 |
|---|---|
| `CHIBURU_FOCUS=auto` | focusがあるアプリを自動で特殊化する |
| `CHIBURU_FOCUS=off` | 通常ビルドを作る |
| `CHIBURU_FOCUS=required` | 特殊化できることをビルド条件にする |

例:

```sh
CHIBURU_FOCUS=required rake build
```

## テスト

```sh
rake test
```

目的別には次を使います。

```sh
rake test:integration
rake test:focus
rake test:vm
rake test:wasm_size
```

## 生成物を作り直す

```sh
rake rebuild
```

Rakeは入力ファイルと設定の更新を見て必要な生成物だけを更新します。
