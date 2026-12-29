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

リクエストヘッダーは CGI 名で読みます。`name` が `"ACCEPT_LANGUAGE"` なら、`env["HTTP_ACCEPT_LANGUAGE"]` と `env["HTTP_" + name]` は同じ項目を指します。クライアントがキーを自由に指定できると、認証情報やアプリが `env` に保存した値を読み出せるので注意してください。

既定の WasmGC と JS String を使う場合、`fetch` は本文を読む前にヘッダーを保存します。入力項目を限定していないときは、Ruby が HTTP ヘッダーの値を必要とした時点で同期的に取得できます。直接の `key?` では存在だけを問い合わせることもできます。`HTTP_HOST` にはリクエスト URL を使います。本文のメタデータ、必須項目、値の検証が必要な項目は最初に渡します。Worker は `fields` で値を上書きでき、`null` を指定するとその項目を渡しません。

```sh
APP="$PWD/app.rb" BUILD_DIR="$PWD/build/my-app" rake static:release
```

配布ファイルは `build/my-app/static/release/` に出ます。`app.wasm` と `app.mjs` は同じビルドのものを使います。

## Gem や Sinatra を使う

Rack の `config.ru` がある場合は、`APP` にそのファイルを指定します。Gem はアプリの `Gemfile` を使って Bundler でインストールします。入口と別の場所に Gemfile がある場合は、`CHIBURU_BUILD_OPTIONS` の `capture.gemfile` で指定します。

Sinatra のルートやフィルターは、[ブログの例](../examples/sinatra-blog/app.rb)のように `get`、`post`、`before` で宣言します。ビルド時に Sinatra が宣言を実行し、Chiburu が登録済みのルートとフィルターを使ってリクエスト処理を解析します。パスの照合と名前付きパラメーターの取り出しはリクエストごとに行います。

[記事 API](../examples/articles-api/app.rb) と[ブログ](../examples/sinatra-blog/app.rb)は `Sinatra::Base` の production 環境の既定設定を使います。セッションは無効で Rack::Protection は有効です。ミドルウェアが検査できるリクエストヘッダーは、Worker が Rack 環境に渡す項目に限られます。[記事 API の設定](../examples/articles-api/README.ja.md)ではリクエスト元を示すヘッダーを省いています。

Sinatra は `app.rb` と同じ階層の `views` と `public` を探します。ブログには `public` ディレクトリがないため、静的ファイル配信は無効になります。Chiburu はハンドラーの解析でテンプレートとローカル変数名を確定します。

- [記事 API の config.ru](../examples/articles-api/config.ru)
- [Sinatra ブログの config.ru](../examples/sinatra-blog/config.ru)
- [ERB ビューを使う](../examples/sinatra-blog/README.ja.md#erbビュー)

### Cookie セッション

通常の Cookie には `request.cookies` と `response.set_cookie` を使います。渡すヘッダーを絞る場合は `HTTP_COOKIE` を含めます。

[Sinatra のセッション](../validation/rack-remote-token/config.ru)は `enable :sessions` で有効にできます。Rack が固定長のトークン比較を使えるように `sinatra/base` より前に `openssl` を読み込みます。送信元や CSRF トークンの検証に使うヘッダーも Worker から渡してください。

```ruby
require 'openssl'
require 'sinatra/base'

class Blog < Sinatra::Base
  enable :sessions
end
```

[ストアを明示する例](../validation/rack-session/config.ru)では `config.ru` の `run` の前に `use Rack::Session::Cookie, serialize_json: true` を置きます。こちらの構成でもルートから `session[:count]` や `session.destroy` が使えます。ただし、Sinatra の `sessions?` は無効のままなので、セッション用の `Rack::Protection::RemoteToken` は自動では入りません。状態を変更するリクエストには別途 CSRF 対策が必要です。

64 バイト以上のランダムな鍵を Worker のシークレットに登録し、リクエストごとに渡します。セッションを引き継ぐデプロイ間では同じ鍵を使います。本番の鍵を Ruby ソースやビルド設定に入れないでください。暗号化には実行時のバインディングだけを使います。鍵がない場合や短すぎる場合、リクエストは失敗します。

```js
return app.fetch(request, {bindings: {sessionSecret: env.SESSION_SECRET}})
```

HTTPS を使い、運用環境に合わせて Cookie 属性を指定してください。既存アプリを移行する場合は [Cookie 形式と有効期間の制約](ruby-compatibility.ja.md#cookie-セッション)を確認してください。

### ビルド時の遅延ロード

`APP` から静的ビルドするとき、型解析が `autoload` 登録済みの定数を読むと、Chiburu は初期化に使った `Ruby::Box` で対応する Ruby ファイルを実行します。テンプレート生成などの部分評価で同じファイルを `require` した場合も対象です。追加の定義や状態変更を記録してから、更新した初期状態で解析をやり直します。たとえばブログでは、レスポンス本文の型検査で `Rack::Files`、ERB の生成で Tilt のテンプレート実装が必要になります。

読み込みの副作用は、その分岐を通らないリクエストも含め、すべてのリクエストの初期状態に反映されます。初回アクセスの時刻や順序に依存する処理には使えません。リクエストごとにファイル名を決めて読み込むこともできません。初期化の順序を指定したい場合は、明示的な `require` や `capture.preload_constants` が使えます。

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
    puts JSON.generate(d1_migrations: {DB: "examples/sinatra-blog/migrations"}, capture: {
      gemfile: ARGV.fetch(0),
      environment: {"APP_ENV" => "production", "RACK_ENV" => "production"}
    })
  ' "$app_dir/Gemfile")" \
  rake static:release
```

Ruby や ERB を編集しながら Wasm で動作を確かめるには、[ローカルでの増分ビルド](development.ja.md#ソースを編集しながら-wasm-で確認する)も利用できます。

## Cloudflare Workers で動かす

Worker から生成した `app.mjs` の `instantiate` に Wasm モジュールを渡します。戻ってきたアプリの `app.fetch(request)` が HTTP 応答を返します。データベースを使う場合は、リクエストの D1 バインディングを `app.fetch(request, {bindings: {databases: {DB: env.DB}}})` として渡します。Worker の起動手順と設定例は以下を参照してください。

- [ローカルで Worker を起動する](../examples/sinatra-blog/README.ja.md#cfでworkerを起動する)
- [D1 を接続する](cloudflare-d1.ja.md)

Ruby の実行状態はリクエストごとに作ります。リクエストをまたいで保存するデータには D1 などを使います。

### HTTP 本文を読むタイミング

既定では `app.fetch` が本文を読み終えてから Rack を呼びます。`bodyLimit` は本文の上限バイト数です。上限を超えるとストリームをキャンセルし、413 を返します。`onBodyTooLarge` で応答を指定できます。Rack 入力フレーム全体の上限は 1 MiB です。遅延転送するヘッダーの値は、最初に読み取る時点でこの上限に算入します。アプリの実行前にヘッダーのサイズを制限する場合は、Worker で `app.fetch` を呼ぶ前に検査します。

- **先に長さを確定する**　`{bodyLimit: 32768, measuredLength: true}` は受信バイト数を `CONTENT_LENGTH` に設定します。[ブログ](../examples/sinatra-blog/worker-runtime.mjs)は Access と Origin の検査後にこの方法でフォームを渡します。
- **必要になってから読む**　WasmGC と JSPI を使う場合、`{bodyLimit: 32768, deferBody: true}` で Ruby が本文を必要とするまで読み込みを遅らせられます。最初に全体を読み、その後の `rewind` では保存したバイト列を使います。`body` や `measuredLength` と併用できません。本文を使わない経路ではサイズも検査しません。WasmGC または JSPI が使えない場合は先に本文を読みます。上限超過を必ず副作用より先に検出したい場合は既定の読み方を使ってください。

## アプリ独自の外部サービスを接続する

static AOT では `CHIBURU_BUILD_OPTIONS` の `host_services` に、Ruby のクラス、WIT の型定義、JS の実装、リクエストごとに渡す接続先を登録できます。[Workers KV の読み出し例](../validation/host-services/)では、Ruby から `Settings.get(key)` を呼びます。

```sh
APP=validation/host-services/app.rb BUILD_DIR=build/settings \
  CHIBURU_BUILD_OPTIONS="$(cat validation/host-services/options.json)" rake static:release
```

[設定ファイル](../validation/host-services/options.json)の `wit` と `adapter` は、ビルドを実行するディレクトリからの相対パスか絶対パスです。Worker で `SETTINGS` に KV 名前空間を割り当て、`app.fetch(request, {bindings: {settings: env.SETTINGS}})` として渡します。

- [WIT](../validation/host-services/kv.wit) の `world host` はインターフェースを一つインポートします。各操作は静的 AOT で扱える型を使い、`result<T, string>` を返します。ここでは `T` が `option<string>` です。
- [Ruby](../validation/host-services/settings.rb) では登録したクラスのクラスメソッド内から、レシーバーを省いて `__wit_get(key)` を呼びます。操作名に含まれるハイフンはアンダースコアに置き換えます。
- [自己完結した JS ファイル](../validation/host-services/kv.mjs)で、同期関数 `createKV` を名前付きでエクスポートします。関数は設定の `binding` が指す値を受け取り、操作名をキーとするオブジェクトを返します。操作が Promise を返す場合は `async` を `true` にし、JSPI を利用します。
- `{ok: null}` は Ruby の `nil`、`{ok: ""}` は空文字列になります。`{err: "…"}` や接続先の Promise の拒否は `RuntimeError` になります。どの例外を捕捉し、どの HTTP 応答にするかは Ruby 側で決めます。

接続先の値はその呼び出しの RubyState と一緒に保持されます。[KV の結果を D1 に渡す例](../validation/host-services/composed.rb)では、同じ `bindings` に `settings` と `databases` を渡します。JS アダプターは Worker の権限で実行するため、信頼できるコードだけを登録してください。

### 行を Ruby の Hash として受け取る

[名簿の例](../validation/host-services/directory.json)では、[WIT](../validation/host-services/directory.wit) の `search` が返す `results` を Hash の配列に変換します。[Ruby 側](../validation/host-services/directory.rb)からは `people[0]["name"]` で読めます。JS アダプターは公開 WIT の全フィールドを返します。

```json
{
  "row_maps": {
    "search": {"field": "results", "key": "label", "tag": "format",
               "variants": ["content", "enabled", null, "count"]},
    "messages": {"key": "language"}
  }
}
```

- 操作ごとに一つのリストを指定できます。成功値がリストなら `field` を省きます。各行は、要素のリストだけを持つレコードです。
- 要素の先頭は `key` で指定した `string` です。次が値一つなら `messages` のようにキー名だけを指定します。値の型は `string`、`list<u8>`、`s64`、`bool` に対応します。
- 値を切り替える場合はキーの次に `u8` を置き、名前を `tag` に指定します。`variants` の添字がタグです。上の例で `format` が 0 なら `content`、2 なら Ruby の `nil` になります。定数の `true`、`false` も指定できます。
- 同じキーは後の値が優先されます。各行は独立した Hash です。`share_layout: false` を指定すると、行の変換を保ったまま転送時の列情報の共有を止められます。

## ビルドが止まったら

- Gem が読み込めない場合は、対象の Gemfile で `bundle install` を実行したか確認します。
- 未読の定数が報告されたら、登録先のファイルとロードパスを確認します。`PREPARED` だけを渡す場合は追加ロードできないため、`APP` からビルドしてください。
- Ruby 側でヘッダーが読めない場合は、CGI 名と、入力を絞る設定 `request_field_names` を指定していればその内容を確認します。`Content-Type` と `Content-Length` は `CONTENT_TYPE`、`CONTENT_LENGTH` です。
