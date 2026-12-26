[English](README.md)

# Sinatraブログ

D1に保存した記事を公開し、Cloudflare Accessで認証した編集者が投稿を作成できます。`config.ru` がRackアプリの入口です。`Gemfile.lock` でSinatraと依存Gemのバージョンを固定しています。

管理画面のPOSTでは、WorkerがAccessとOriginを検査し、`application/x-www-form-urlencoded` と `multipart/form-data` を受け付けます。生成したJSが本文を最大32 KiBまで読み、実測したバイト数を `CONTENT_LENGTH` としてRackに渡します。multipartの `Content-Type` には境界パラメーターを含めます。Rackが初めてmultipartのフォームを要求したときに、生成したJSがUTF-8のテキストフィールドを解析します。Rackはフィールドの順序と重複を受け取り、フォームの展開とキャッシュを行います。

一覧の検索語と投稿フォームはRackが解析し、アプリはSinatraの `params` から値を取得します。`/?q=沖縄` は題名または本文に「沖縄」を含む最新3件を表示します。`q` が空なら最新3件を表示します。同じ名前の単一値を複数送ると最後の値が使われ、クエリとフォームで同名ならフォームの値が優先されます。壊れたパーセント表記は400、必須項目の空欄や無効なUTF-8は422です。

投稿ルートでは `title: String => title` のように、ハッシュパターンで必須項目の型を確認しながら値を取り出します。題名は200バイト、本文は8,000バイトまでです。どちらも有効なUTF-8で、空白を取り除いても文字が残る必要があります。保存時には前後の空白も保持します。

4つのルートを `app.rb` のSinatraクラスに宣言します。SinatraがHTTPメソッドとパスを照合し、Mustermannが名前付きパラメーターを取り出します。

管理画面の認証は `before "/admin/*"` にまとめています。Sinatraはルートを実行する前にこのフィルターを呼びます。たとえば `/admin/missing` は未認証なら403、認証済みなら404を返します。`/administrator/missing` はフィルターの対象外です。

| URL | 表示 |
| --- | --- |
| `/` | 最新3件の記事一覧 |
| `/articles/hello-chiburu` | 記事本文 |
| `/articles/missing` | HTTP 404 |
| `GET /admin/posts/new` | 編集者向け投稿フォーム |
| `POST /admin/posts` | 保存後に303で記事へ転送。同じスラッグがある場合は409 |

投稿後は Sinatra の `redirect path, 303` で記事へ転送します。既定ではリクエストのオリジンと記事のパスから絶対 URL を組み立てるため、`Location` には `https://blog.example.com/articles/hello-chiburu` のような URL が入ります。

ブログ全体を静的AOTでビルドできます。配布したWorkerの一覧、検索、投稿をworkerdとローカルD1で検証しています。

ブログのGemと開発用npmパッケージをインストール後、リポジトリのルートで次を実行すると、CRubyから一時的なローカルD1に接続して投稿、検索、入力エラーを検証できます。

```sh
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" bundle exec ruby validation/check_sinatra_blog_access.rb --local-d1
```

## ビルド時の事前変換

リポジトリのルートで次を実行すると、Rack の入口を確認できます。

```sh
APP="$PWD/examples/sinatra-blog/config.ru" BUILD_DIR="$PWD/examples/sinatra-blog/build/prepare" \
  rake app:prepare
cat examples/sinatra-blog/build/prepare/app-prepare/manifest.json
```

`stages` には `rack_builder` が記録され、`entry_source` から Rack の入口を確認できます。その後、リクエスト処理の解析中に、必要なビューをコンパイルします。

`config.ru` は `run Blog` でアプリケーションのクラスを登録します。CloudflareのミドルウェアがAccessの認証情報とD1の接続を渡し、初回の呼び出しでSinatraが既定のミドルウェアを組み立てます。HEADでは、その中の `Rack::Head` がGETと同じ本文の長さをヘッダーに残し、本文を空にします。管理画面へのリクエストはWorkerがオリジンとCloudflare Accessの認証情報を確認してから渡します。

Sinatra の production 環境の既定設定で Rack::Protection が動きます。Mustermann はルートの固定部分でもパーセントエンコードされた文字を照合します。`/articles/%68ello` と `/%61rticles/hello` のどちらでも `params["slug"]` は `hello` です。Worker が Access の認証情報を渡すのは管理用のパスを直接指定した場合に限ります。`/%61dmin/posts/new` のように管理ルートに一致しても認証情報がない場合、Ruby のフィルターが拒否します。

Worker が Ruby に渡す Rack の項目はビルド設定で指定したものに限ります。管理用の POST では Worker が `Origin` を検査します。Sinatra の例外出力は `stdio.write` を通して Worker のログに送ります。たとえば D1 の障害時には、バックトレースを含まない 500 応答をクライアントに返します。

```ruby
get "/articles/:slug" do
  slug = params["slug"]
  not_found unless valid_slug?(slug)

  post = db.prepare("SELECT title, body FROM posts WHERE slug = ?").bind(slug).first
  not_found unless post
  erb :post, locals: {title: post["title"], post:}
end
```

Mustermannがルートやフィルターの登録時に作った構文木を使い、Chiburuはビルド時にパラメーターごとの変換処理を決めます。たとえば `:slug` に専用の変換がないことはこの時点で分かります。実際のスラッグはリクエストのパスから取り出します。

## ERBビュー

記事ルートでは `views/post.erb` の出力が `views/layout.erb` の `<%= yield %>` に入ります。一覧では `<% posts.each do |post| %>` で記事を順に取り出し、1件ずつ `views/post_link.erb` を描画します。記事本文やメールアドレスをHTMLに埋め込むときは `<%= escape_html(value) %>` を使います。

ブログとプレビューは[共通のヘルパー](html_helpers.rb)から `Rack::Utils.escape_html` を呼びます。記事は元の文字列のまま保存し、HTML のテキストや引用符で囲んだ属性値に埋め込むときに一度だけエスケープします。描画済みの部分テンプレートやレイアウトの `yield` には再度適用しません。

HTML のエスケープだけでは、URL の `?` や `#` はそのまま残ります。記事のスラッグは英小文字と数字のまとまりをハイフンでつないだ80バイト以内の文字列に限定します。投稿後の転送先と[一覧のリンク](views/post_link.erb)は同じ `article_path` で組み立てます。規則に合わないスラッグは投稿時に422、詳細ページで404になります。既存データに含まれている場合、一覧にはリンクを付けずに題名を表示します。

Sinatra は [app.rb](app.rb) のあるディレクトリをアプリのルートとし、その下の [views](views/) からテンプレートを探します。Tilt のテンプレート実装は[ビルド時の遅延ロード](../../docs/app.ja.md#ビルド時の遅延ロード)で読み込みます。ページを追加するときは ERB ファイルを作り、解析時に名前と `locals` のキーが分かる形で `erb` を呼びます。ビューの編集後は再ビルドしてください。

解析時に Sinatra がファイルを探し、Tilt が呼び出しごとのスコープとローカル変数名に合わせてメソッドを生成します。読み込んだファイルはビルドの依存関係に加わります。Wasm では Sinatra がレイアウトの選択や部分描画を制御し、生成したメソッドにそのリクエストの値とブロックを渡します。リクエストで任意のファイルを指定して読み込むことはできません。[生成と実行の分け方](../../docs/mruby.ja.md#コード生成の部分評価)

`rake check:erb_views` で、描画した HTML と文字列のエンコーディングを CRuby と比較できます。Rack プレビューは[ビューのヘルパー](html_helpers.rb)から直接 Tilt を呼びます。ブログ本体は Sinatra の `erb` を使います。

### Wasmでビューを試す

リポジトリのルートで実行します。`preview.rb` はメモリ上の見本記事で同じビューを表示します。`HTTP_X_PREVIEW_TEXT` で見本の文字列を指定できます。ヘッダーのバイト列が正しい UTF-8 でない場合は、描画前に422を返します。

```sh
APP="$PWD/examples/sinatra-blog/preview.rb" BUILD_DIR="$PWD/examples/sinatra-blog/build/preview" \
  CHIBURU_BUILD_OPTIONS='{"capture":{"gemfile":"examples/sinatra-blog/Gemfile"}}' rake static:release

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

Nixを使わない場合はCRuby 4.0、Rake、Cargo、[ハッシュパターンの修正を適用した mruby 4.1.1](../../docs/mruby.ja.md) の `mrbc`、WABTの `wat2wasm`、Node.js 24.22以降を用意し、`MRBC`、`WAT2WASM`、`NODE` に各実行ファイルの絶対パスを設定します。

リポジトリのルートで次を実行します。Gemはアプリの `vendor/bundle` にインストールします。

```sh
cargo build --release --locked --bin chiburu-analysis
pnpm install --frozen-lockfile
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" bundle config set --local path vendor/bundle
```

続いて、同じディレクトリで次を実行します。

```sh
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" BUNDLE_FROZEN=true bundle install
rake check:sinatra_blog
```

このタスクはCRubyのリクエスト試験を実行し、同じ `config.ru` から `examples/sinatra-blog/build/static/release/` に `app.wasm` と `app.mjs` を生成します。生成したWorkerの試験は、同梱のマイグレーションをSQLiteに適用し、認証・投稿・再表示・重複・不正入力を確認します。コンパイルだけを行う設定は[Web アプリの作り方](../../docs/app.ja.md#ビルド対象のアプリを切り替える)にあります。

ビルド済みのWorkerをworkerdでも検証するには、リポジトリのルートで次を実行します。

```sh
rake check:sinatra_blog_workerd
```

このタスクは `cf build --mode local-access` のバンドルを読み込み、HTTP 応答をローカルD1と模擬Access認証で検証します。未認証の管理画面リクエストは、模擬認証を無効にしたWorkerで検証します。D1は試験ごとに作成され、書き込みは試験内で完結します。

## cfでローカルD1を確認する

`pnpm install --frozen-lockfile` で `cf` とViteをインストールします。マイグレーションとSQLの実行はWasmのビルド前でもできます。`--local` はローカルD1を指定します。[cfのローカル開発ガイド](https://developers.cloudflare.com/cf/projects/)

[0002](migrations/0002_strict_posts.sql) は既存の ID と記事を引き継ぎ、`posts` を STRICT テーブルにします。文字列列に BLOB が入っていると移行は失敗します。既存のデータベースでは事前に下の SQL で該当する記事を確認してください。[ビルド時の結果列の型解析](../../docs/cloudflare-d1.ja.md)には同じマイグレーションを使います。

```sql
SELECT id FROM posts
WHERE typeof(slug) != 'text' OR typeof(title) != 'text' OR typeof(body) != 'text';
```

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
