[English](architecture.md)

# アーキテクチャ

Chiburu はビルド時に Ruby アプリの初期化を済ませます。その状態を使ってリクエスト処理を解析し、Cloudflare Workers で読み込める Wasm と JavaScript を作ります。

## ビルドの流れ

以下は、Hello や記事 API が使う `static-aot` の流れです。リポジトリのルートで `APP` と `BUILD_DIR` を指定して `rake static:release` を実行します。

```mermaid
flowchart TD
    Source["Ruby ソース・config.ru・Gem"]
    Settings["ビルド設定"]
    Capture["前処理・バイトコード化・初期化"]
    Prepared["prepared.json"]
    Analyze["Rust でリクエスト処理を解析"]
    Plan["実行時に必要な処理の計画"]
    Emit["Wasm の生成・縮小・検証"]
    Package["配布ファイルを作成"]
    Host["WIT 契約・ホスト実装"]
    Wasm["app.wasm"]
    JavaScript["app.mjs"]
    Manifest["release.json"]

    Source --> Capture
    Settings --> Capture
    Capture -->|"ルート・定数・初期化済みの値"| Prepared
    Settings -->|"リクエストの入力条件"| Prepared
    Prepared --> Analyze --> Plan --> Emit --> Package
    Host --> Package
    Package --> Wasm
    Package --> JavaScript
    Package --> Manifest
```

Chiburu は `mrbc` で各ファイルをコンパイルし、リンクしたバイトコードを Ruby に変換して `Ruby::Box` 内で初期化します。共通コアは `core.json` に、初期化済みのアプリは `application.json` に保存します。アプリのコードだけを変更した場合は共通コアを再利用できます。

`prepared.json` は、これらの情報にリクエストの入力条件を加えた中間ファイルです。解析では、HTTP メソッドやパスなど、リクエストが来るまで決まらない値を扱います。その値に応じて動作するコードを Wasm にします。

`BUILD_DIR/static/release/` に配布ファイルができます。`app.wasm` は Ruby の処理を実行し、`app.mjs` は Worker の HTTP 入出力と Wasm をつなぎます。`release.json` には、選ばれた実行方式などのビルド情報が入ります。

Gemfile と Ruby ソースをどう統合し、初期化の結果を Rust に渡すかは、[Chiburu が mruby を使うところ](mruby.ja.md) で解説します。

## Worker がリクエストを処理する流れ

```mermaid
flowchart TD
    Request["HTTP リクエスト"]
    Worker["Worker と app.mjs"]
    Wasm["app.wasm のリクエスト専用インスタンス"]
    Rack["Ruby の Rack アプリ"]
    D1["Cloudflare D1"]
    Response["HTTP レスポンス"]

    Request --> Worker
    Worker -->|"Rack の入力"| Wasm
    Wasm --> Rack
    Rack -->|"応答と、必要に応じた D1 呼び出し"| Wasm
    Wasm <-->|"WIT 経由の D1 呼び出しと結果"| Worker
    Worker <-->|"SQL の実行と結果"| D1
    Wasm -->|"ステータス・ヘッダー・本文"| Worker
    Worker --> Response
```

JavaScript 側はコンパイル済みの Wasm モジュールを再利用し、リクエストごとにインスタンスを作ります。アプリは `call(env)` で入力を受け取り、Rack の応答を返します。D1 を使うときは、Ruby の呼び出しを JavaScript が受け取り、D1 の結果を Wasm に返します。

- [Web アプリの作り方](app.ja.md)
- [Cloudflare D1 の使い方](cloudflare-d1.ja.md)
- [ビルド途中の確認方法](development.ja.md#ビルドの途中を確認する)
