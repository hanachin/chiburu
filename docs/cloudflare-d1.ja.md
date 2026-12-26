[English](cloudflare-d1.md)

# ChiburuからCloudflare D1を使う

構成全体は [Sinatraブログ](../examples/sinatra-blog/README.ja.md) で確認できます。アプリのビルド方法とD1のマイグレーションを含みます。

アプリの `config.ru` に `Cloudflare::Rack` を追加し、使うD1バインディング名を登録します。Chiburuは `require "chiburu/cloudflare"` で同梱ライブラリを読み込みます。登録した名前はリクエストごとの `env["cloudflare.env"]` から参照できます。下の例を単体でビルドする場合はGemfileに `rack` を指定します。

```ruby
# config.ru
require "chiburu/cloudflare"

class Notes
  def call(env)
    db = env["cloudflare.env"].DB
    sql = "SELECT title FROM notes WHERE id = ?"
    note = db.prepare(sql).bind(env["QUERY_STRING"].to_s).first
    if note
      [200, {"content-type" => "text/plain"}, [note["title"].to_s]]
    else
      [404, {}, ["not found"]]
    end
  end
end

use Cloudflare::Rack, d1: ["DB"]
run Notes.new
```

名前を文字列やSymbolで指定するときは `env["cloudflare.env"]["DB"]` も使えます。

| Ruby API | 戻り値または効果 |
|---|---|
| `db.prepare(sql)` | まだ実行していない文を作る |
| `stmt.bind(*values)` | 値を束縛した新しい文を返す。元の文は再利用できる |
| `stmt.first` | 先頭の行を文字列キーのHashで返す。該当なしは `nil` |
| `stmt.run`、`stmt.all` | `Cloudflare::D1::Result` を返す。`rows`、`changes`、`last_row_id` で結果を取得する |

`prepare` と `bind` はRuby側で文を組み立てます。実行メソッドごとにWasmからJSを一度だけ呼び、Host側でD1の `prepare`、`bind`、実行を行います。既存の型付きWIT境界でSQL・引数・結果を渡し、JSPIでPromiseを待ちます。

## Workerとの接続

`cloudflare.config.ts` の `worker.env` に、Ruby側で登録した名前で `bindings.d1(...)` を設定します。Workersが読み込んだコンパイル済みWasmとリクエストのバインディングを、次のように生成済みJSへ渡します。

```js
import wasm from "./build/static/release/app.wasm";
import { instantiate } from "./build/static/release/app.mjs";

const app = await instantiate(wasm);

export default {
  fetch(request, env) {
    return app.fetch(request, { bindings: { databases: { DB: env.DB } } });
  },
};
```

標準の [WasmGC 構成](development.ja.md#wasmgc-でのインスタンス共有)では、モジュール直下の `await instantiate(wasm)` が最初の `fetch` の前に共有インスタンスを作ります。この時点では D1 への接続も RubyState の作成も行いません。

共有する `app` には利用者の情報を持たせず、今回の `env.DB` と、必要であれば `accessIdentity` を `fetch` の `bindings` にまとめて渡します。`bindings` を省略したときだけ、`instantiate` に渡した `databases` と `accessIdentity` が使われます。

`app.fetch` は呼び出すたびに新しい [RubyState](architecture.ja.md#ruby-の実行状態とホストの分離) を作ります。D1 の結果を待つ間も、同じインスタンスで別のリクエストを処理できます。結果が戻ると、問い合わせを行った呼び出しが元の RubyState と D1 バインディングで再開します。

D1 の行を Hash に変換する規則は[サービスの宣言](../runtime/host/services.json)にあります。`kind` で `nil`、整数、テキスト、バイト列、真偽値を選びます。列を共有できる条件や Hash の格納方法は[外部サービス共通の規則](architecture.ja.md#外部サービスの接続)に従います。

D1の文字列は、Wasmが参照付きの応答を要求したときに、リクエスト内のJS文字列として保持します。参照を使わない型付き応答はUTF-8で符号化します。BLOBはバイト列として渡します。[ホスト文字列の扱い](development.ja.md#ホスト文字列)

## SELECT の結果列を型解析に使う

`CHIBURU_BUILD_OPTIONS` の `d1_migrations` に、バインディングごとのマイグレーションディレクトリを指定できます。相対パスの基準はリポジトリのルートです。

```json
{"d1_migrations":{"DB":"examples/sinatra-blog/migrations"}}
```

[ビルド処理](../build/d1_columns.mjs)は、信頼できるアプリ内の `*.sql` をファイル名順にメモリ上の SQLite に適用します。リモートの D1 には接続しません。ソースにある SQL リテラルを SQLite で準備し、結果列の由来と NULL 制約を調べます。

たとえば `SELECT slug, title FROM posts` で、`posts` が [STRICT テーブル](https://www.sqlite.org/stricttables.html)で `title` が `TEXT NOT NULL` なら、`post["title"]` は UTF-8 の String です。`BLOB` は ASCII-8BIT の String、`INTEGER` と `INT` は Integer です。NULL を許す列には `nil` も加わります。行を取得できない場合は引き続き `first` が `nil` を返します。

対象は単一テーブルの列を直接選択するクエリです。別名やプレースホルダーも使えます。動的な SQL、式を返す列、結合、通常のテーブルには汎用の行処理を使います。型解析の対象となった行の変更や外部への受け渡しがあり、読み取り専用だと証明できない場合は、全クエリに汎用の行処理を使って再ビルドします。Wasm は実際の応答の列数、順序、列名、型、NULL の可否を確認します。宣言と異なる応答は Ruby へ渡す前に拒否します。配布先にも同じマイグレーションを適用してください。

## 現時点の範囲

- 引数は `nil`、文字列、JSの精度範囲内の整数、有限浮動小数点数、真偽値、`Cloudflare::D1::Blob`。生成Wasmでの引数の型や個数は静的AOTの制約を受けます。
- 行の値は `nil`、文字列、精度範囲内の整数、真偽値、バイナリ文字列。浮動小数点数の結果はエラーになります。D1の失敗はRuby側の `RuntimeError` になります。
- 固定SQLも、実行に必要な引数と一緒にHostへ渡します。ステートメントのキャッシュや、固定SQLを生成JSへ移す最適化は今後の検討事項です。
- ローカル検証はNode.jsのJSPIとSQLiteアダプターで行います。有効な接続設定を持つ実D1での検証は別途必要です。

`rake check:cloudflare` で、通常の `static:release` を通してD1とAccessの動作を確かめられます。[ビルド環境の準備](../README.ja.md#最初の-rack-アプリ)
