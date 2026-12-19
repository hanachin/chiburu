[日本語](README.ja.md)

# Chiburu Articles API

A Sinatra JSON API that stores articles in D1. Build the Ruby application with Chiburu and run it in a local Cloudflare Workers environment.

## Run locally

[Build the app](#build-from-ruby-source) first. Then use Node.js 24 to run the following from `examples/articles-api`.

```sh
pnpm install --frozen-lockfile
pnpm start
```

Open `http://127.0.0.1:8787`. The first start initializes D1 with two sample articles. New articles persist in `.data/` across restarts. Writes are unauthenticated in this local example.

## Endpoints

| Method | Path | Successful response |
| --- | --- | --- |
| GET | `/api/articles` | `200 OK`. The 20 newest articles, newest first, with `slug` and `title`. |
| POST | `/api/articles` | `201 Created`. The new article and a `Location: /api/articles/<slug>` header. |
| GET | `/api/articles/<slug>` | `200 OK`. The article's `slug`, `title`, and `body`. |
| HEAD | Same paths as GET | Same status as GET, with an empty body. |

### List, create, and fetch articles

Run in another terminal.

```sh
base=http://127.0.0.1:8787
curl -sS "$base/api/articles"

curl -i "$base/api/articles" \
  -H 'Content-Type: application/json' \
  --data-binary '{"slug":"first-snow","title":"初雪","body":"京都で雪を見ました。"}'

curl -sS "$base/api/articles/first-snow"
```

POST accepts three strings, `slug`, `title`, and `body`, in any key order. A slug uses lowercase ASCII letters and digits in groups separated by hyphens and is at most 80 bytes. The title is at most 200 bytes and the body at most 8,000 bytes. Both must contain a non-whitespace character. Lengths are measured in UTF-8 bytes.

| Status | Condition |
| --- | --- |
| 400 | Invalid JSON or UTF-8, or a number, nesting depth, or element count outside Chiburu's supported range. |
| 404 | Unknown article or path. |
| 405 | Method not allowed. The `Allow` header lists supported methods. |
| 409 | An article with the same slug already exists. |
| 413 | Request body exceeds 32 KiB. |
| 415 | POST media type is other than `application/json`. |
| 422 | A field is missing or has an invalid type, format, or size. |

## Implementation and checks

The Worker accepts only `application/json` for article creation. It checks the media type before reading the body and passes the normalized type to Rack. The Worker also sets `CONTENT_TYPE` to `application/json` for empty input streams on other routes. This lets the compiler rule out form parsing. Clients can omit the header on GET and HEAD.

`app.rb` uses `require "json"`, parses POST bodies with `JSON.parse`, and checks the resulting hash. It catches `JSON::ParserError` and returns 400. The list uses an array of D1 rows. Create, detail, and error responses use hashes. `JSON.generate` serializes each response.

`config.ru` loads `chiburu/cloudflare` and connects D1 with `use Cloudflare::Rack, d1: ["DB"]`. The implementation loaded by `require "json"` parses and generates JSON in the packaged JavaScript. With the default WasmGC build, only `d1.execute` needs [access to an external service](../../docs/development.md#wasmgc-instance-sharing). Inserts use bound D1 parameters. A unique slug constraint prevents concurrent posts from creating duplicates.

With static AOT, `JSON.parse` returns string keys by default. Pass `symbolize_names: true` to get symbol keys, including in nested hashes. `JSON.generate` writes symbol keys as strings. Supported values include nested hashes and arrays, strings, booleans, `nil`, and signed 61-bit integers. This path does not support floating-point numbers.

```sh
pnpm test
```

The checks run with workerd and a temporary local D1 database. They cover listing, creation, lookup, invalid input, concurrent posts, and restarts. They use their own server and database.

## Build from Ruby source

Use Nix with flakes enabled on Linux or Apple Silicon macOS. Run from the repository root.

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

Release files are in `examples/articles-api/build/static/release/`.
