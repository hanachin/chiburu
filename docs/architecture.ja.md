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

[リクエスト処理の型解析](type-analysis.ja.md) では、Rust が初期化済みの状態と入力条件から、Wasm に残す処理をどう決めるかを解説します。

## Wasm の生成と配布サイズ

型解析で決まったリクエスト処理を Wasm の関数に変換します。たとえば、引数の型に応じて同じ Ruby メソッドから複数の関数ができることがあります。関数の本体が同じなら一つにまとめ、定数など一部だけが異なる場合は、その値を引数で渡すと小さくなるかを調べます。

### 命令の生成

[src/wasm.rs](../src/wasm.rs) の `lower` は、関数ごとに `wast` の抽象構文木（AST）を組み立てます。定型的な命令列には [compiler/wasm-templates/](../compiler/wasm-templates/) のマクロを使います。マクロはコンパイラのビルド時にテンプレートを Rust の命令生成コードに展開します。

[src/wasm_commands.rs](../src/wasm_commands.rs) は命令の生成時に、関数呼び出し、変数の参照、制御命令の位置を記録します。[src/function_locals.rs](../src/function_locals.rs) は到達しない関数や未使用のローカル変数を取り除きます。[src/wasm_temporaries/](../src/wasm_temporaries/) は呼び出し関係を使って式の計算結果の保存先を決めます。

### 関数の共有とサイズの比較

名前解決後、[resolved.rs](../src/wasm_compact/resolved.rs) は AST を数値インデックス付きの命令に変換します。[generated.rs](../src/wasm_compact/generated.rs) は定数畳み込み、同一関数の共有、インライン化、不要な引数の削除を行います。[families.rs](../src/wasm_compact/families.rs) は特殊化した関数の間で処理を共有する方法を比較します。

[src/wasm_compact/](../src/wasm_compact/) は命令、分岐先、ローカル変数、エンコード済みの断片を関数ごとに保持します。最適化の候補間で変更のない関数を共有し、命令を書き換えた箇所の位置情報を更新します。サイズの比較には可変長整数やセクション長を含むバイト数を使います。

### 配布用モジュールの選択

通常の静的ビルドでは `ReleasePlan` が生成した命令を保持し、ローカル変数の統合や分岐の最適化に使います。Binaryen を使う場合は、元のモジュールと `wasm-opt` が生成した各候補をそれぞれ Rust で最適化し、サイズを比較します。候補ごとに一度読み込んだ命令を保持するため、選んだ候補に対してそのまま最適化を続けられます。

配布時には、実行時に変更できるグローバル変数を検査し、識別用のエクスポートを除きます。ビルドは Wasm の形式と、ホストとの入出力に使うインポートとエクスポートを検証します。

| 確認したい情報 | `BUILD_DIR` からの相対パス |
| --- | --- |
| 生成した関数とローカル変数 | `static/compiled/manifest.json` の `emission_optimization` と `function_locals` |
| 最適化の候補と採否 | `static/compiled/app.compaction.json` |
| インターフェース検証に使う中間モジュール | `static/compiled/application.wasm` |
| Worker に配布するモジュール | `static/release/app.wasm` |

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
