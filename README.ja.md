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
- ブラウザーや Node.js から、文字列を受け取って返す Ruby の処理を呼ぶ。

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

## ブラウザーから Ruby を呼ぶ

`Chiburu.export` でブロックに名前を付けると、生成した JS から同期的に呼び出せます。[WANI の例](examples/wani/app.rb)では HTML のエスケープ処理を公開します。

```ruby
require 'wani/core/safe_html'

Chiburu.export(:escape) do |text|
  Wani::Core::SafeHTML.escape(text)
end
```

上の開発環境で、信頼できる [WANI のソース](https://github.com/ledsun/wani/tree/c91e657e67dd8b269a1033b0577ff88ccef42bc8) の `lib` を指定します。次のコマンドは同じメソッドを [Rack から呼ぶ版](examples/wani/rack.rb)もビルドし、両方の出力を CRuby と照合します。

```sh
ruby examples/wani/check.rb /path/to/wani/lib
```

[スライド分割の差分テスト](examples/wani/check_slides.rb)では、BOM と CRLF を正規化し、WANI の `front_matter` と `split_slides` を順に呼びます。設定、スライド本文、警告数、例外の有無を CRuby と照合します。フロントマターの JSON 数値と `time_limit * 60_000` などの計算結果は、符号付き 61 ビットの整数に限ります。Markdown から HTML への変換は含みません。WANI と依存する gem の `lib` を指定してください。`--bench` を付けると、初期化後の 1・10・50 枚の分割と JSON 生成にかかる時間も測定します。

```sh
ruby examples/wani/check_slides.rb /path/to/wani/lib /path/to/kramdown/lib /path/to/kramdown-parser-gfm/lib /path/to/rexml/lib /path/to/rouge/lib
```

[コードブロックの差分テスト](examples/wani/check_codeblock.rb)では、インデント付きコードブロックを一つ含む文書を扱います。Wasm 側では Kramdown の `parse_codeblock` と WANI の `SafeHTML#render` を呼び、生成した HTML を CRuby 上の WANI が文書全体から生成した結果と照合します。

```sh
ruby examples/wani/check_codeblock.rb /path/to/wani/lib /path/to/kramdown/lib /path/to/kramdown-parser-gfm/lib /path/to/rexml/lib /path/to/rouge/lib
```

[リスト項目の差分テスト](examples/wani/check_list_line.rb)では、Kramdown の `parse_first_list_line` を呼び出し、本文、インデント幅、生成した 3 本の正規表現の照合結果を CRuby と比較します。対象は個々の行で、リストの入れ子の解析は含みません。

[属性リストの差分テスト](examples/wani/check_attributes.rb)では、CRuby と Wasm の両方で Kramdown の `parse_attribute_list` を呼び出します。属性の重複や引用符のエスケープを含む入力で、ID、クラス、タイトル、参照リストを比較します。

[オプションの差分テスト](examples/wani/check_options.rb)では、Kramdown の `Options.parse` の戻り値と不正な入力の例外処理を CRuby と比較します。`typographic_symbols`、`syntax_highlighter_opts`、`link_defs` の YAML（URL だけの場合にタイトルとして `nil` を補う処理を含む）、`footnote_nr` の整数表記、`smart_quotes` の実体参照名とコードポイントの混在、`toc_levels` の重複を含むリストと範囲が対象です。GFM のライブラリパスも渡すと、カンマ区切りの `gfm_quirks` を Symbol に変換する処理も検査します。

```sh
ruby examples/wani/check_list_line.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_attributes.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_options.rb /path/to/kramdown/lib /path/to/rexml/lib /path/to/kramdown-parser-gfm/lib
```

[再帰するブロックの差分テスト](examples/wani/check_blockquotes.rb)では、CRuby と Wasm の両方で Kramdown の空行・引用・インデント付きコードブロックのパーサーを使います。既定では構文木を、`--html` を付けるとその木から WANI の `SafeHTML#render` が生成した HTML を比較します。どちらもインライン構文の解析は省きます。

[定義の差分テスト](examples/wani/check_definitions.rb)では、脚注・リンク・略語の定義と段落を組み合わせ、インライン解析前のブロックの種類、値、子の並びを CRuby と比較します。脚注内に別の定義がある場合も含みます。

[要素変換の差分テスト](examples/wani/check_element_converter.rb)では、Kramdown の変換器に空の HTML 要素を渡します。別名や同じタグの繰り返し、該当するメソッドがない場合も含め、変換後の要素の種類と並びを CRuby と比較します。本文を含む `<code>` 要素では、文字参照を展開した結果も照合します。複数のテキストを子に持つリンクでは、文字参照の変換後に残る子要素の種類と順序を照合します。

[文字参照の差分テスト](examples/wani/check_entities.rb)では、Kramdown のすべての名前付き文字参照と数値文字参照の例を使います。コードポイント、変換後の文字、番号で引き直したときのオブジェクトの同一性を CRuby と比較します。

```sh
ruby examples/wani/check_blockquotes.rb --html /path/to/wani/lib /path/to/kramdown/lib /path/to/kramdown-parser-gfm/lib /path/to/rexml/lib /path/to/rouge/lib
ruby examples/wani/check_definitions.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_element_converter.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_entities.rb /path/to/kramdown/lib /path/to/rexml/lib
```

`examples/wani/build/app/static/release/` の `app.mjs` と `app.wasm` を同じディレクトリで配信します。ブラウザーの ES モジュールから次のように呼べます。

```js
import {instantiate} from "./app.mjs";

const bytes = await (await fetch(new URL("./app.wasm", import.meta.url))).arrayBuffer();
const app = await instantiate(bytes);
console.log(app.escape("<猫>")); // &lt;猫&gt;
```

- 1 回のビルドで公開できる入口は `Chiburu.run` または `Chiburu.export` の一つです。公開名は英字か `_` で始まる ASCII の英数字と `_` で指定します。`then` は予約名です。
- WasmGC と JavaScript String Builtins が必要です。インスタンスは共有し、Ruby の状態は呼び出すたびに初期化時の状態から作ります。HTTP の環境やリクエストは不要です。
- 入力は UTF-8 換算で 1 MiB までの JS 文字列です。単独のサロゲートや不正な UTF-8 の出力は `TypeError`、入力の長さ超過は `RangeError`、未捕捉の Ruby 例外は `Error` になります。
- 静的 AOT で戻り値が `String` と判定できる処理が対象です。非同期のホスト呼び出しは使えません。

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
