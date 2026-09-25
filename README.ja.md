[English](README.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/chiburu-logo-transparent-white.svg">
  <img src="docs/images/chiburu-logo-transparent-black.svg" alt="Chiburu" width="180">
</picture>

# Chiburu

**キレッキレでさ、キラキラ！**

Chiburuは、アプリケーションの初期化後の状態と型情報を使ってRubyを最適化します。
不要なメソッド、IREP、ランタイム機能を削除し、Rubyをエッジで輝かせます。

> Chiburuは開発中です。公開APIと生成物の形式は変わることがあります。

## 特徴

- **Application Shaped**: メソッド、IREP、VM機能、Host処理をアプリごとに選びます。
- **Focus**: 初期化後の状態を保存し、実行時に必要な処理だけを残します。
- **明確な境界**: Rubyの処理と外部資源を小さなHost APIで分けます。
- **要求ごとの実行**: GCなしのVMを要求ごとに作り、状態を要求間で共有しません。

```mermaid
flowchart LR
  A["Rubyアプリ"] --> B["focusまで初期化"]
  B --> C["型と到達性を解析"]
  C --> D["アプリ専用VM"]
  D --> E["WorkerまたはCLI"]
```

VMはRust `no_std`で実装し、mruby 4.0 RITEを実行します。RubyをWasm命令へ直接変換するコンパイラーではありません。

Chiburuの名前は、沖縄の言葉で「頭」を表す「チブルー」（tʃiburu）に由来します。

## できること

- 小さなroute DSL、Rack形式、JSON、Regexp、Timeを使うWorker向けWebアプリ
- Ruby、Node.js、Wasmランタイムなしで動くLinux/macOS CLI

## 最初のWebアプリ

`app.rb`へ保存します。

```ruby
class App < Chiburu::App
  get "/hello/:name" do
    render "Hello, #{request.params["name"]}!\n",
      content_type: "text/plain; charset=utf-8"
  end
end

Chiburu.run(App.new)
```

```sh
nix develop
pnpm install --frozen-lockfile
rake build
rake dev
```

`http://127.0.0.1:3000/hello/Ada`へアクセスします。Cloudflare Workersへ配備する場合は`pnpm exec wrangler deploy`を使います。詳しくは[Webアプリガイド](docs/app.ja.md)を参照してください。

Rack形式の`call(env)`も使えます。

```ruby
class App
  def call(env)
    [200, {"content-type" => "text/plain"}, ["Hello, Chiburu!\n"]]
  end
end


app = App.new
Chiburu.focus
Chiburu.run(app)
```

## 最初のCLI

```sh
CHIBURU_APP=examples/cli/echo.rb rake build:cli
printf 'hello\n' | ./dist/cli/app
```

成果物は`dist/cli/app`です。macOSではIntel版、Apple Silicon版、Universal版をCIから生成できます。詳しくは[CLIガイド](docs/cli.ja.md)を参照してください。

## 知りたいこと

| 目的 | 資料 |
|---|---|
| 向いている用途と制約を知る | [利用ガイド](docs/usage.ja.md) |
| route、params、responseを書く | [Webアプリ](docs/app.ja.md) |
| JSON、Regexp、Time、Host資源を使う | [Host資源](docs/host-backends.ja.md) |
| 単体CLIを作る | [CLI](docs/cli.ja.md) |
| ビルド、テスト、配備を行う | [開発手順](docs/development.ja.md) |
| 公開APIを確認する | [API](docs/api.ja.md) |
| focusを配置する | [Focus](docs/focus.ja.md) |
| 実行構成を理解する | [アーキテクチャ](docs/architecture.ja.md) |
| メモリ上限を設定する | [VM設定](docs/vm-configuration.ja.md) |
| Rubyの対応範囲を確認する | [対応範囲](docs/whole-coverage.ja.md) |
| ライセンスを確認する | [Notices](docs/notices.ja.md) |
