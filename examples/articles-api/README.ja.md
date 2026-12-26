[English](README.md)

# Chiburu 記事API

Sinatraで定義し、記事をD1に保存するJSON APIです。ChiburuでRubyアプリをビルドし、ローカルのCloudflare Workers環境で実行できます。

## ローカルで起動する

ソースから試す場合は、先に下記の手順でビルドします。Node.js 24で `examples/articles-api` ディレクトリから実行します。

```sh
pnpm install --frozen-lockfile
pnpm start
```

`http://127.0.0.1:8787` で起動します。初回にD1を初期化して見本記事を2件作ります。作成した記事は `.data/` に保存され、再起動後も取得できます。ローカルで試すサンプルなので、書き込みの認証は省略しています。

## API一覧

| メソッド | パス | 成功時の応答 |
|---|---|---|
| GET | `/api/articles` | `200 OK`。最新20件を新しい順で返す。各要素は `slug` と `title` |
| POST | `/api/articles` | `201 Created`。作成した記事と `Location: /api/articles/<slug>` |
| GET | `/api/articles/<slug>` | `200 OK`。記事の `slug`、`title`、`body` |
| HEAD | GETと同じパス | GETと同じステータス。応答本文は空 |

### 一覧、作成、取得

別の端末で次を実行します。

```sh
base=http://127.0.0.1:8787
curl -sS "$base/api/articles"

curl -i "$base/api/articles" \
  -H 'Content-Type: application/json' \
  --data-binary '{"slug":"first-snow","title":"初雪","body":"京都で雪を見ました。"}'

curl -sS "$base/api/articles/first-snow"
```

POSTには `slug`、`title`、`body` の3つの文字列を指定します。キー順は自由です。スラッグは小文字の英数字をハイフンで区切った形式で80 B以下、タイトルは200 B以下、本文は8,000 B以下です。タイトルと本文には空白以外の文字が必要です。サイズはUTF-8のバイト数です。

| ステータス | 条件 |
|---|---|
| 400 | JSONやUTF-8が不正、またはChiburuが扱う数値・入れ子・要素数の範囲を超える |
| 404 | 記事またはパスが存在しない |
| 405 | パスが受け付けないメソッド。許可するメソッドを `Allow` に返す |
| 409 | 同じスラッグの記事がある |
| 413 | リクエスト本文が32 KiBを超える |
| 415 | POSTのメディア型が `application/json` 以外 |
| 422 | 必須項目、項目の型、形式、サイズのいずれかが不正 |

## 実装と動作確認

Workerは起動時に共有の `app` を作り、リクエストごとにD1を渡します。パスとメディア型はRubyで判定します。記事詳細のGETと405の判定には同じMustermannのルートを使い、どちらでもスラッグを一度だけデコードします。Sinatraがルート選択前に本文をフォームとして読まないよう、Rackミドルウェアの `ArticleInput` が入力を `env["articles.input"]` に移します。

Sinatra 既定の Rack::Protection を使います。Sinatra が返す JSON 応答には `X-Content-Type-Options: nosniff` が付きます。

この API は同一オリジンのブラウザーから利用する想定です。[Worker](worker.mjs) はこの例の[送信元ポリシー](same-origin.mjs)を明示的に有効にしています。応答を検査するミドルウェアでは書き込み後に拒否する場合があるため、本文の読み込みや D1 へのアクセスに先立って判定します。Cloudflare や生成 JS の既定の動作には含まれません。`Origin` があればリクエスト先のオリジンとの一致を求めます。`Referer` があれば、同じオリジンを持つ、ユーザー情報を含まない HTTP または HTTPS の絶対 URL に限ります。`Sec-Fetch-Site` は `same-origin` と `none` を許可します。いずれか一つでも検査に失敗すると 403 を返します。

これらのヘッダーは [Ruby に渡す項目](build-options.json) に含めていません。生成された `app.fetch` を Worker を通さずに呼ぶ場合は、この検査を行いません。ヘッダーを送らない `curl` などのクライアントも利用できます。送信元の検査で利用者の身元や投稿権限は確認できません。

記事作成ルートで `application/json` を確認してから本文を読みます。生成したJSは[遅延読み込み](../../docs/app.ja.md#http-本文を読むタイミング)で受信量を32 KiBに制限します。パスやメディア型の検査で拒否したリクエストの本文は読みません。GETとHEADでは `Content-Type` を省略できます。

`app.rb` は `require "json"` を使います。POSTの本文を `JSON.parse` でHashに変換し、入力項目を検証します。不正なJSONは `JSON::ParserError` を捕まえて400を返します。一覧はD1の行の配列を使い、詳細・作成・エラーはHashを作ります。どの応答も `JSON.generate` でJSON文字列に変換します。

`config.ru` で `require "chiburu/cloudflare"` を読み込み、`use Cloudflare::Rack, d1: ["DB"]` でD1を渡します。`require "json"` で読み込む互換実装は、生成したJSでJSONを解析・生成します。[外部サービス](../../docs/development.ja.md#wasmgc-でのインスタンス共有)を通じてD1へのアクセス、時刻の取得、診断の出力を行います。WorkerはSinatraのエラー出力を `console.error` に送ります。挿入にはD1の束縛パラメーターを使い、スラッグの一意制約で同時投稿時の重複を防ぎます。

静的 AOT では `JSON.parse` の既定で文字列キーの Hash を返します。`symbolize_names: true` を指定すると、入れ子も含めてキーを Symbol にします。`JSON.generate` は Symbol キーを文字列として出力します。入れ子の Hash と配列、文字列、真偽値、`nil`、符号付き61ビットの整数を扱えます。浮動小数点はこの経路の対応範囲外です。

```sh
pnpm test
```

workerdと一時的なローカルD1で、一覧、作成、詳細、入力エラー、同時投稿、サーバーの再起動を検証します。実行中のサンプルサーバーや `.data/` は使いません。

## Rubyを変更してビルドする

Linux または Apple Silicon の macOS で、Flakes を有効にした Nix を使います。リポジトリのルートで実行します。

```sh
nix develop
pnpm install --frozen-lockfile
cargo build --release --locked --bin chiburu-analysis
app_dir="$PWD/examples/articles-api"
BUNDLE_GEMFILE="$app_dir/Gemfile" bundle config set --local path vendor/bundle
BUNDLE_GEMFILE="$app_dir/Gemfile" BUNDLE_FROZEN=true bundle install

APP="$app_dir/config.ru" BUILD_DIR="$app_dir/build" \
  CHIBURU_URI_HOST=1 CHIBURU_BUILD_OPTIONS="$(cat "$app_dir/build-options.json")" \
  rake static:release
```

ビルド出力は `examples/articles-api/build/static/release/` にあります。
