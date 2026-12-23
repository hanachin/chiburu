[English](app.md)

# Web アプリの作り方

Chiburu は Rack の `call(env)` をアプリの入口にします。まず [Hello のビルド](../README.ja.md#最初の-rack-アプリ) で環境を用意してください。

## Rack アプリを書く

次のコードを `app.rb` に保存します。

```ruby
class App
  def call(env)
    if env["PATH_INFO"] == "/hello"
      [200, {"content-type" => "text/plain; charset=utf-8"}, ["こんにちは\n"]]
    else
      [404, {"content-type" => "text/plain"}, ["Not found\n"]]
    end
  end
end

Chiburu.run(App.new)
```

`env` はリクエストの情報を持つ Hash です。`REQUEST_METHOD` で HTTP メソッド、`PATH_INFO` でパスを読めます。戻り値は `[ステータス, ヘッダー, 本文]` です。ヘッダー名は小文字で書き、同じヘッダーを複数返す場合は値を配列にします。

```sh
APP="$PWD/app.rb" BUILD_DIR="$PWD/build/my-app" rake static:release
```

配布ファイルは `build/my-app/static/release/` に出ます。`app.wasm` と `app.mjs` は同じビルドのものを使います。

## Gem や Sinatra を使う

Rack の `config.ru` がある場合は、`APP` にそのファイルを指定します。Gem はアプリの `Gemfile` を使って Bundler でインストールします。入口と別の場所に Gemfile がある場合は、`CHIBURU_BUILD_OPTIONS` の `capture.gemfile` で指定します。

Sinatra のルートやフィルターは、[ブログの例](../examples/sinatra-blog/app.rb)のように `get`、`post`、`before` で宣言します。ビルド時に Sinatra が宣言を実行し、Chiburu が登録済みのルートとフィルターを使ってリクエスト処理を解析します。パスの照合と名前付きパラメーターの取り出しはリクエストごとに行います。

両サンプルともセッションを無効にしています。Chiburu でビルドするときは、`config.ru` で `chiburu/rack` と `chiburu/sinatra` を読み込みます。[ブログ](../examples/sinatra-blog/app.rb)ではエンジンを読み込み、ビューのディレクトリを指定します。使うファイルとローカル変数名は、ハンドラーの解析で確定します。

- [記事 API の config.ru](../examples/articles-api/config.ru)
- [Sinatra ブログの config.ru](../examples/sinatra-blog/config.ru)
- [ERB ビューを使う](../examples/sinatra-blog/README.ja.md#erbビュー)

## ビルド対象のアプリを切り替える

同じリポジトリで複数のアプリを扱うときは、アプリごとに `APP` と `BUILD_DIR` を指定します。記事 API とブログには、Gem の入れ方とビルドに必要な設定を載せています。

- [記事 API をビルドする](../examples/articles-api/README.ja.md#rubyを変更してビルドする)
- [ブログをビルドする](../examples/sinatra-blog/README.ja.md#ビルド)

ブログをビルドだけする場合は、ルートで次を実行します。

```sh
app_dir="$PWD/examples/sinatra-blog"
BUNDLE_GEMFILE="$app_dir/Gemfile" bundle config set --local path vendor/bundle
BUNDLE_GEMFILE="$app_dir/Gemfile" BUNDLE_FROZEN=true bundle install

CHIBURU_URI_HOST=1 APP="$app_dir/config.ru" BUILD_DIR="$app_dir/build" \
  CHIBURU_BUILD_OPTIONS="$(ruby -rjson -e '
    puts JSON.generate(capture: {
      gemfile: ARGV.fetch(0),
      preload_constants: ["Rack::Multipart"],
      environment: {"APP_ENV" => "production", "RACK_ENV" => "production"}
    })
  ' "$app_dir/Gemfile")" \
  rake static:release
```

## Cloudflare Workers で動かす

Worker から生成した `app.mjs` の `instantiate` に Wasm モジュールを渡します。戻ってきたアプリの `app.fetch(request)` が HTTP 応答を返します。データベースを使う場合は、リクエストの D1 バインディングを `app.fetch(request, {bindings: {databases: {DB: env.DB}}})` として渡します。Worker の起動手順と設定例は以下を参照してください。

- [ローカルで Worker を起動する](../examples/sinatra-blog/README.ja.md#cfでworkerを起動する)
- [D1 を接続する](cloudflare-d1.ja.md)

Ruby の実行状態はリクエストごとに作ります。リクエストをまたいで保存するデータには D1 などを使います。

### HTTP 本文を読むタイミング

既定では `app.fetch` が本文を読み終えてから Rack を呼びます。`bodyLimit` は本文の上限バイト数です。上限を超えるとストリームをキャンセルし、413 を返します。`onBodyTooLarge` で応答を指定できます。Rack 入力フレーム全体の上限は 1 MiB です。

- **先に長さを確定する**　`{bodyLimit: 32768, measuredLength: true}` は受信バイト数を `CONTENT_LENGTH` に設定します。[ブログ](../examples/sinatra-blog/worker-runtime.mjs)は Access と Origin の検査後にこの方法でフォームを渡します。
- **必要になってから読む**　WasmGC と JSPI を使う場合、`{bodyLimit: 32768, deferBody: true}` で Ruby が本文を必要とするまで読み込みを遅らせられます。最初に全体を読み、その後の `rewind` では保存したバイト列を使います。`body` や `measuredLength` と併用できません。本文を使わない経路ではサイズも検査しません。WasmGC または JSPI が使えない場合は先に本文を読みます。上限超過を必ず副作用より先に検出したい場合は既定の読み方を使ってください。

## ビルドが止まったら

- Gem が読み込めない場合は、対象の Gemfile で `bundle install` を実行したか確認します。
- 静的解析で未読の定数が見つかった場合は、診断に表示された定数名とファイルを確認します。ビルド時に読み込める定数なら、`capture.preload_constants` に指定できます。
- Ruby 側でヘッダーが読めない場合は、入力を絞る設定 `request_field_names` に `HTTP_IF_NONE_MATCH` のような CGI 名が入っているか確認します。`Content-Type` と `Content-Length` は `CONTENT_TYPE`、`CONTENT_LENGTH` です。
