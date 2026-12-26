[日本語](README.ja.md)

# Sinatra blog

The blog publishes articles stored in D1. Editors authenticate with Cloudflare Access to create posts. The Rack entry point is `config.ru`, and `Gemfile.lock` pins Sinatra and its dependencies.

For admin POST requests, the Worker checks Access and Origin and accepts URL-encoded or multipart forms. The generated adapter reads up to 32 KiB and sends the actual byte count to Rack as `CONTENT_LENGTH`. A multipart Content-Type must include the boundary. The packaged JavaScript parses UTF-8 text fields on Rack's first request for the multipart form. Rack receives field order and duplicates, expands the form, and caches it.

Rack parses search queries and form data. The app reads them from Sinatra's `params`. For example, `/?q=沖縄` returns the three newest articles containing “沖縄” in the title or body. An empty query returns the latest three articles. For repeated scalar fields, the last value wins. Form fields take precedence over query parameters. Malformed percent encoding returns 400. Blank required fields or invalid UTF-8 return 422.

The post route uses hash patterns such as `title: String => title` to check and bind each required field. The title can contain up to 200 bytes and the body up to 8,000 bytes. Both must contain valid UTF-8 and remain nonempty after `strip`. The stored text retains its original whitespace.

`app.rb` declares four routes in the Sinatra class. Sinatra matches the HTTP method and path, and Mustermann extracts named parameters.

The `before "/admin/*"` filter runs before admin routes. For example, `/admin/missing` returns 403 for an unauthenticated request and 404 for an authenticated request. `/administrator/missing` lies outside the filter.

| URL | Result |
| --- | --- |
| `/` | The three newest articles |
| `/articles/hello-chiburu` | Article body |
| `/articles/missing` | HTTP 404 |
| `GET /admin/posts/new` | Editor's post form |
| `POST /admin/posts` | Redirects to the saved article with a 303 or returns 409 for a duplicate slug. |

After saving a post, the blog calls Sinatra’s `redirect path, 303`. Sinatra builds an absolute `Location` from the request origin and article path, for example `https://blog.example.com/articles/hello-chiburu`.

Static AOT can build the whole blog. Its listing, search, and publishing routes are checked with workerd and local D1.

After installing the gems and JavaScript dependencies, run the following from the repository root to check posting, search, and input errors from CRuby against a temporary local D1 database.

```sh
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" bundle exec ruby validation/check_sinatra_blog_access.rb --local-d1
```

## Inspect preprocessing

Run from the repository root to inspect the Rack entry point.

```sh
APP="$PWD/examples/sinatra-blog/config.ru" BUILD_DIR="$PWD/examples/sinatra-blog/build/prepare" \
  rake app:prepare
cat examples/sinatra-blog/build/prepare/app-prepare/manifest.json
```

The manifest lists `rack_builder` under `stages`. Follow `entry_source` to see the Rack entry point. Chiburu compiles the views as it analyzes request handling.

`config.ru` registers the application class with `run Blog`. The Cloudflare middleware supplies the Access identity and D1 binding. Sinatra builds its default middleware stack on the first call, including `Rack::Head`, which preserves the GET content length and omits the body on HEAD. The Worker checks the admin origin and Cloudflare Access identity before forwarding a request.

Sinatra uses its production defaults, including Rack::Protection. Mustermann accepts percent-encoded letters in the route itself. Both `/articles/%68ello` and `/%61rticles/hello` give `params["slug"]` the value `hello`. The Worker supplies an Access identity only for the literal admin prefix. The Ruby filter rejects a matching route without that identity, including `/%61dmin/posts/new`.

The Worker passes only the configured Rack fields. It checks `Origin` itself before an admin POST. Sinatra writes exception diagnostics through `stdio.write` to the Worker log. For example, if D1 fails, the client receives a 500 response without the backtrace.

```ruby
get "/articles/:slug" do
  slug = params["slug"]
  not_found unless valid_slug?(slug)

  post = db.prepare("SELECT title, body FROM posts WHERE slug = ?").bind(slug).first
  not_found unless post
  erb :post, locals: {title: post["title"], post:}
end
```

Chiburu uses the syntax trees Mustermann builds when Sinatra registers routes and filters to determine which parameters need conversion. For example, the compiler can tell that `:slug` has no custom converter. The compiled Ruby code extracts the slug from the request path.

## ERB views

The article route renders `views/post.erb` into `<%= yield %>` in `views/layout.erb`. The index loops over the rows with `<% posts.each do |post| %>` and renders `views/post_link.erb` for each post. Use `<%= escape_html(value) %>` when inserting values such as article text or email addresses into HTML.

The blog and preview call `Rack::Utils.escape_html` through [the same helper](html_helpers.rb). Store the original text and escape it once when inserting it into HTML text or a quoted attribute. Leave the HTML produced by partials and the layout's `yield` intact.

HTML escaping preserves URL delimiters such as `?` and `#`. A slug can contain up to 80 bytes of lowercase ASCII letters and digits, with single hyphens between groups. Both the post-publication redirect and [the index link](views/post_link.erb) use `article_path`. Invalid slugs return 422 on submission and 404 on the detail route. The index shows the escaped title of an invalid imported row without a link.

Sinatra uses the directory containing [app.rb](app.rb) as the application root and finds templates in [views](views/). Chiburu [loads the Tilt engine at build time](../../docs/app.md#lazy-loading-at-build-time). To add a page, create its ERB file and call `erb` with a known name and local keys. Rebuild after editing a view.

During analysis, Sinatra finds each file and Tilt generates a method for the scope and local keys at that call site. The compiler tracks the files those calls read. In Wasm, Sinatra controls layout selection and nested rendering. The generated methods receive the actual request values and the layout block. A request cannot select an arbitrary file from disk. See [how the compiler separates generation from execution](../../docs/mruby.md#partial-evaluation-of-generators).

`rake check:erb_views` compares rendered HTML and string encodings with CRuby. The Rack preview calls Tilt directly through [the view helpers](html_helpers.rb). The blog uses Sinatra’s own `erb` method.

### Preview views in Wasm

Run from the repository root. `preview.rb` renders the same views with in-memory sample posts. Set `HTTP_X_PREVIEW_TEXT` to supply sample text. The preview returns 422 before rendering if the header bytes are invalid UTF-8.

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

## Configure Access

1. Create a [Cloudflare Access application](https://developers.cloudflare.com/cloudflare-one/access-controls/policies/app-paths/) for `/admin/*` on the blog's hostname and allow your editors.
2. Set the build environment variable `ACCESS_AUD` to that application's audience tag. Set `ADMIN_ORIGIN` to the browser-facing origin, such as `https://blog.example.com`. Omit the path and trailing slash. `cloudflare.config.ts` passes both values to the Worker.

The Worker checks `ctx.access.aud` and the origin and passes the identity from `ctx.access.getIdentity()` through WIT. `use Cloudflare::Access` exposes it as a hash with string keys in `env["cloudflare.identity"]`. Read the address with `env["cloudflare.identity"]["email"]`. Other fields and nested arrays and objects are preserved. Unauthenticated requests receive `nil`. See [Access in Workers](https://developers.cloudflare.com/workers/configuration/cloudflare-access/).

Browser POST requests must have an `Origin` that exactly matches `ADMIN_ORIGIN`. The form limit is 32 KiB. Post data goes to D1 as bound parameters.

## Build

With Nix flakes enabled, run `nix develop` from the repository root on Linux (x86_64 or aarch64) or Apple Silicon macOS. The shell provides the build and local validation tools and sets `MRBC`, `WAT2WASM`, and `NODE`.

Outside Nix, install CRuby 4.0, Rake, Cargo, [mruby 4.1.1 with the hash pattern fix](../../docs/mruby.md) for `mrbc`, WABT's `wat2wasm`, and Node.js 24.22 or newer. Set `MRBC`, `WAT2WASM`, and `NODE` to their absolute paths.

Run from the repository root. Bundler installs gems in the app's `vendor/bundle`.

```sh
cargo build --release --locked --bin chiburu-analysis
pnpm install --frozen-lockfile
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" bundle config set --local path vendor/bundle
```

In the same directory, run the following.

```sh
BUNDLE_GEMFILE="$PWD/examples/sinatra-blog/Gemfile" BUNDLE_FROZEN=true bundle install
rake check:sinatra_blog
```

The task runs CRuby request checks and builds `app.wasm` and `app.mjs` from the same `config.ru` into `examples/sinatra-blog/build/static/release/`. It applies the included migrations to SQLite and checks authentication, posting, redisplay, duplicates, and invalid input. See [Web applications](../../docs/app.md#switch-between-apps) for the build command without checks.

Run the following from the repository root to check the built Worker with workerd.

```sh
rake check:sinatra_blog_workerd
```

The task uses the bundle from `cf build --mode local-access` and checks responses with local D1 and simulated Access authentication. It checks unauthenticated admin requests with the simulated identity disabled. Each run uses a fresh database.

## Check local D1 with cf

`pnpm install --frozen-lockfile` installs `cf` and Vite. You can run migrations and SQL before building the Wasm. Use `--local` to select local D1. See the [cf project guide](https://developers.cloudflare.com/cf/projects/).

[Migration 0002](migrations/0002_strict_posts.sql) preserves existing IDs and articles and makes `posts` a STRICT table. A BLOB in a text column will stop the migration. Check an existing database with the query below before applying it. [Result column analysis](../../docs/cloudflare-d1.md) uses the same migrations.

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

The query returns `hello-chiburu` and `island-notes`. Outside Nix, prefix each `cf` command with `pnpm exec`. Local state is in `.cloudflare/state`. Older samples stored it in `.wrangler/state`.

## Run the Worker with cf

After building the Wasm, run this from the app directory.

```sh
cf dev --mode local-access
```

Open `http://127.0.0.1:8787/admin/posts/new` to try simulated Access authentication. Run `cf dev` to check unauthenticated responses. `cf build` writes the Worker and Wasm to `.cloudflare/output/v1/`.

For a remote environment, set `CHIBURU_D1_DATABASE_ID` to the target database ID. See [Use Cloudflare D1 from Chiburu](../../docs/cloudflare-d1.md).
