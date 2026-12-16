[English](README.md)

# Sinatraブログ

D1に保存した記事を公開し、Cloudflare Accessで認証した編集者が投稿を作成できます。`config.ru` がRackアプリの入口です。`Gemfile.lock` でSinatraと依存Gemのバージョンを固定しています。

Workerは管理画面のPOSTで `application/x-www-form-urlencoded` または `multipart/form-data` の本文を最大32 KiBまで渡します。multipartの `Content-Type` には境界パラメーターを含めます。Rackが初めてmultipartのフォームを要求したときに、生成したJSがUTF-8のテキストフィールドを解析します。Rackはフィールドの順序と重複を受け取り、フォームの展開とキャッシュを行います。

一覧の検索語と投稿フォームはRackが解析し、アプリはSinatraの `params` から値を取得します。`/?q=沖縄` は題名または本文に「沖縄」を含む最新3件を表示します。`q` が空なら最新3件を表示します。同じ名前の単一値を複数送ると最後の値が使われ、クエリとフォームで同名ならフォームの値が優先されます。壊れたパーセント表記は400、必須項目の空欄や無効なUTF-8は422です。

4つのルートを `app.rb` のSinatraクラスに宣言します。SinatraがHTTPメソッドとパスを照合し、Mustermannが名前付きパラメーターを取り出します。

管理画面の認証は `before "/admin/*"` にまとめています。Sinatraはルートを実行する前にこのフィルターを呼びます。たとえば `/admin/missing` は未認証なら403、認証済みなら404を返します。`/administrator/missing` はフィルターの対象外です。

| URL | 表示 |
| --- | --- |
| `/` | 最新3件の記事一覧 |
| `/articles/hello-chiburu` | 記事本文 |
| `/articles/missing` | HTTP 404 |
| `GET /admin/posts/new` | 編集者向け投稿フォーム |
| `POST /admin/posts` | 記事の保存。成功時は303、同じスラッグがある場合は409 |

ブログ全体を静的AOTでビルドできます。配布したWorkerの一覧、検索、投稿をworkerdとローカルD1で検証しています。ビルドでは `capture.preload_constants` に `Rack::Multipart` を指定します。

ブログのGemと開発用npmパッケージをインストール後、リポジトリのルートで次を実行すると、CRubyから一時的なローカルD1に接続して投稿、検索、入力エラーを検証できます。

```sh
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" bundle exec ruby validation/check_sinatra_blog_access.rb --local-d1
```

## ビルド時の事前変換

リポジトリのルートで次を実行すると、ブログのERB展開とRack入口の準備までを試せます。

```sh
APP="$PWD/examples/sinatra-blog/config.ru" BUILD_DIR="$PWD/examples/sinatra-blog/build/prepare" \
  CHIBURU_BUILD_OPTIONS='{"capture":{"erb_views":{"app.rb":"views"}}}' rake app:prepare
cat examples/sinatra-blog/build/prepare/app-prepare/manifest.json
```

`stages` には `sinatra` と `rack_builder` が記録されます。`sources` の `app.rb` でERB展開後のRubyを、`entry_source` でRackの入口を確認できます。

記事ルートは通常のSinatra DSLで定義します。`params["slug"]` がデコード済みの記事IDです。たとえば `/articles/%68ello` では `hello` が渡ります。固定部分の `/articles/` はURLに記載された文字列をそのまま照合します。

```ruby
get "/articles/:slug" do
  article(env, params["slug"])
end
```

Chiburuのビルド時に `Chiburu::Sinatra.resolve_lazy_route_states(Blog)` と `resolve_lazy_filter_states(Blog)` がMustermannのパラメーター変換表を準備します。Sinatraが登録したパターンと変換表を初期化済みの状態で保存します。

## ERBビュー

`app.rb` から `erb :post, locals: {title: post["title"], post: post}` と呼ぶと、`views/post.erb` の出力が `views/layout.erb` の `<%= yield %>` に入ります。記事・メールアドレスなどの値をHTMLに埋め込む箇所では `<%= escape_html(value) %>` を使います。

公開ブログの `escape_html` は `Rack::Utils.escape_html` を呼びます。ASCIIの置換条件を満たすテキストは、Rackの `.b.gsub!` をJS文字列のまま処理できます。ERBが組み立てた本文にJS文字列がある場合、`app.fetch` は文字列と残りのバイト列を元の順序で組み合わせてHTTP応答を返します。[文字列とHTTP応答](../../docs/strings.ja.md#string-の操作と入出力)

CRubyではSinatraがビューを描画します。Chiburuでは `capture.erb_views` に `{"app.rb":"views"}` を指定します。ビルド時に標準ERBでテンプレートをRubyメソッドに変換し、RustコンパイラがWasmに組み込みます。変更したビューは次のビルドに反映されます。

- UTF-8の `.erb` で `<%= 式 %>`、`<% Rubyコード %>`、`<%# コメント %>` を使えます。Ruby式にはChiburuの対応範囲が適用されます。
- ビュー名は固定のシンボルで指定します。`locals:` はキーが固定のハッシュで渡せます。値はリクエストごとに変わって構いません。
- 既定の `layout.erb` のほか、`layout: :名前`、`layout: false` に対応します。ビュー内の `<%= erb :partial, locals: {...} %>` は既定のレイアウトを重ねません。実行時に組み立てたテンプレート名や文字列、独自のTilt設定は対象外です。

`rake check:erb_views` はこのブログのビューを小さなRackアプリと一緒にWasmにし、CRubyの標準ERBで生成した本文と全バイトを照合します。

### Wasmでビューを試す

リポジトリのルートで実行します。`preview.rb` はメモリ上の見本記事で同じビューを表示します。

```sh
APP="$PWD/examples/sinatra-blog/preview.rb" BUILD_DIR="$PWD/examples/sinatra-blog/build/preview" \
  CHIBURU_BUILD_OPTIONS='{"capture":{"erb_views":{"preview.rb":"views"}}}' rake static:release

node --input-type=module <<'JS'
import {readFile} from "node:fs/promises";
import {instantiate} from "./examples/sinatra-blog/build/preview/static/release/app.mjs";
const app = await instantiate(await readFile("examples/sinatra-blog/build/preview/static/release/app.wasm"));
const {body} = await app.call({REQUEST_METHOD: "GET", PATH_INFO: "/articles/one"});
console.log(new TextDecoder().decode(body));
JS
```

## Accessの設定

1. ブログのホスト名の `/admin/*` を対象とする [Cloudflare Accessアプリケーション](https://developers.cloudflare.com/cloudflare-one/access-controls/policies/app-paths/) を作り、編集者に許可します。
2. ビルドの環境変数 `ACCESS_AUD` に、そのアプリのAUDタグを設定します。`ADMIN_ORIGIN` に `https://blog.example.com` のようなブラウザー側のオリジンを設定します。オリジンにはパスや末尾のスラッシュを付けません。`cloudflare.config.ts` が両方をWorkerへ渡します。

Workerは `ctx.access.aud` とオリジンを照合し、`ctx.access.getIdentity()` が返した認証情報をWITで渡します。`use Cloudflare::Access` が文字列キーの `Hash` として `env["cloudflare.identity"]` に設定します。`env["cloudflare.identity"]["email"]` でメールアドレスを読めます。メール以外の項目や入れ子の配列・オブジェクトも保持します。未認証のリクエストでは `nil` になります。[WorkersのAccess連携](https://developers.cloudflare.com/workers/configuration/cloudflare-access/)

ブラウザーの投稿POSTは、`Origin` が `ADMIN_ORIGIN` に完全一致した場合に通ります。フォーム本文は32 KiBまでです。投稿データはD1の束縛パラメーターとして渡します。

## ビルド

Linux（x86_64・aarch64）と Apple Silicon の macOS では、Flakesを有効にしたNixで、Chiburuのルートから `nix develop` を実行すると、コンパイラとローカル検証に使うツールが揃います。`MRBC`、`WAT2WASM`、`NODE` はNixシェルが設定します。

Nixを使わない場合はCRuby 4.0、Rake、Cargo、mruby 4.0.0の `mrbc`、WABTの `wat2wasm`、Node.js 24.22以降を用意し、`MRBC`、`WAT2WASM`、`NODE` に各実行ファイルの絶対パスを設定します。

リポジトリのルートで次を実行します。Gemはアプリの `vendor/bundle` にインストールします。

```sh
cargo build --release --locked --bin chiburu-analysis
pnpm install --frozen-lockfile
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" bundle config set --local path vendor/bundle
```

続いて、同じディレクトリで次を実行します。

```sh
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" BUNDLE_FROZEN=true bundle install
CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS=0 rake check:sinatra_blog
```

この例では任意の例外引数共有を省略してビルドします。このタスクはCRubyのリクエスト試験を実行し、同じ `config.ru` から `examples/sinatra-blog/build/static/release/` に `app.wasm` と `app.mjs` を生成します。生成したWorkerの試験は、同梱のマイグレーションをSQLiteに適用し、認証・投稿・再表示・重複・不正入力を確認します。コンパイルだけを行う設定は[Web アプリの作り方](../../docs/app.ja.md#ビルド対象のアプリを切り替える)にあります。

ビルド済みのWorkerをworkerdでも検証するには、リポジトリのルートで次を実行します。

```sh
rake check:sinatra_blog_workerd
```

このタスクは `cf build --mode local-access` のバンドルを読み込み、HTTP 応答をローカルD1と模擬Access認証で検証します。未認証の管理画面リクエストは、模擬認証を無効にしたWorkerで検証します。D1は試験ごとに作成され、書き込みは試験内で完結します。

## cfでローカルD1を確認する

`pnpm install --frozen-lockfile` で `cf` とViteをインストールします。マイグレーションとSQLの実行はWasmのビルド前でもできます。`--local` はローカルD1を指定します。[cfのローカル開発ガイド](https://developers.cloudflare.com/cf/projects/)

```sh
cd examples/sinatra-blog
pnpm install --frozen-lockfile
db_id=00000000-0000-4000-8000-000000000001
cf d1 migrations apply "$db_id" --local --mode local-access
cf d1 raw "$db_id" --local --mode local-access --sql 'SELECT slug, title FROM posts ORDER BY id'
```

`hello-chiburu` と `island-notes` の2件が返ります。Nixを使わない場合は各 `cf` コマンドの前に `pnpm exec` を付けます。ローカル状態は `.cloudflare/state` に保存されます。旧サンプルの状態は `.wrangler/state` にあります。

## cfでWorkerを起動する

Wasmをビルドした後、アプリのディレクトリで実行します。

```sh
cf dev --mode local-access
```

`http://127.0.0.1:8787/admin/posts/new` でAccessの模擬認証を使えます。未認証時の応答は `cf dev` で確認できます。`cf build` は配布用のWorkerとWasmを `.cloudflare/output/v1/` に出力します。

リモート環境では `CHIBURU_D1_DATABASE_ID` に対象のD1データベースIDを設定します。WorkerとD1の接続は [ChiburuからCloudflare D1を使う](../../docs/cloudflare-d1.ja.md) を参照してください。
