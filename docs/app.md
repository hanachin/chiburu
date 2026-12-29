[日本語](app.ja.md)

# Web applications

Chiburu uses Rack's `call(env)` as the application entry point. Set up the tools by [building Hello](../README.md#your-first-rack-app).

## Write a Rack app

Save this as `app.rb`.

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

The `env` hash holds request information. Read the HTTP method from `REQUEST_METHOD` and the path from `PATH_INFO`. Return `[status, headers, body]`. Use lowercase header names and an array for a header with multiple values.

Read headers by CGI name. For example, `env["HTTP_ACCEPT_LANGUAGE"]` and `env["HTTP_" + name]` read the same entry when `name` is `"ACCEPT_LANGUAGE"`. Allowing a client to choose the key freely could expose credentials or application data stored in `env`.

With the default WasmGC and JS String settings, `fetch` snapshots headers before reading the body. With an open input contract, Ruby can request a header synchronously on first use. A direct `key?` check can ask just whether it exists. The URL supplies `HTTP_HOST`. Content metadata, required fields and fields with validation constraints travel in the initial request. The Worker can override a value in `fields` or suppress it with `null`.

```sh
APP="$PWD/app.rb" BUILD_DIR="$PWD/build/my-app" rake static:release
```

The build writes release files to `build/my-app/static/release/`. Use `app.wasm` and `app.mjs` from the same build.

## Use gems or Sinatra

For a Rack app with a `config.ru`, set `APP` to that file. Install the app's gems with Bundler. If the Gemfile is in a different directory from the entry point, set `capture.gemfile` in `CHIBURU_BUILD_OPTIONS`.

Declare routes and filters with Sinatra’s `get`, `post`, and `before`, as in the [blog example](../examples/sinatra-blog/app.rb). Sinatra runs these declarations at build time. Chiburu uses the registered routes and filters to analyze request handling. Path matching and extraction of named parameters happen on each request.

The [Articles API](../examples/articles-api/app.rb) and [blog](../examples/sinatra-blog/app.rb) use the production defaults of `Sinatra::Base`. Sessions are off and Rack::Protection is active. Middleware can inspect only the request headers that the Worker passes into the Rack environment. The [API configuration](../examples/articles-api/README.md) omits headers that identify the site making the request.

Sinatra looks for `views` and `public` next to `app.rb`. The blog has no `public` directory, so Sinatra skips static file serving. Chiburu discovers the templates and local names while analyzing the handlers.

- [Articles API config.ru](../examples/articles-api/config.ru)
- [Sinatra blog config.ru](../examples/sinatra-blog/config.ru)
- [Use ERB views](../examples/sinatra-blog/README.md#erb-views)

### Cookie sessions

Use `request.cookies` and `response.set_cookie` for ordinary cookies. If you restrict request headers, include `HTTP_COOKIE`.

[Sinatra sessions](../validation/rack-remote-token/config.ru) use `enable :sessions`. Load `openssl` before `sinatra/base` so Rack selects fixed-length token comparison. Forward all headers used for origin and CSRF checks.

```ruby
require 'openssl'
require 'sinatra/base'

class Blog < Sinatra::Base
  enable :sessions
end
```

The [explicit store example](../validation/rack-session/config.ru) puts `use Rack::Session::Cookie, serialize_json: true` before `run` in `config.ru`. Routes can still use `session[:count]` and `session.destroy`. Mounting the store outside Sinatra leaves `sessions?` false, so Sinatra omits `Rack::Protection::RemoteToken`. Provide CSRF protection separately for state-changing requests in this configuration.

Configure a random Worker secret of at least 64 bytes and pass it on each request. Keep it stable across deployments that share sessions. Never put the deployment secret in Ruby source or build settings. The store uses only the runtime binding for encryption. A missing or short key fails the request.

```js
return app.fetch(request, {bindings: {sessionSecret: env.SESSION_SECRET}})
```

Use HTTPS and set appropriate cookie attributes for the deployment. Read the [cookie format and lifetime limits](ruby-compatibility.md#cookie-sessions) before migrating an existing application.

### Lazy loading at build time

When you build a static app from `APP`, reading a constant registered with `autoload` during type analysis runs the corresponding Ruby file in the original initialization `Ruby::Box`. A generator that calls `require` for a registered feature during partial evaluation can also trigger a load. Chiburu records the new definitions and state changes, then restarts analysis from the updated image. In the blog, checking the response body needs `Rack::Files` and compiling an ERB view needs a Tilt template engine.

Every request starts with the effects of these loads, including requests that skip the branch that triggered them. Avoid initializers that depend on the time or order of first access. Request data cannot select files to load. Use an explicit `require` or `capture.preload_constants` to control initialization order.

## Switch between apps

Set `APP` and `BUILD_DIR` for each app. The sample guides show how to install gems and build each app.

- [Build the Articles API](../examples/articles-api/README.md#build-from-ruby-source)
- [Build the blog](../examples/sinatra-blog/README.md#build)

To build the blog without running its checks, run the following from the repository root.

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

To check Wasm responses as you edit Ruby or ERB, see [local incremental builds](development.md#rebuild-wasm-after-source-edits).

## Run on Cloudflare Workers

In your Worker, pass the Wasm module to `instantiate` from the generated `app.mjs`. Call `app.fetch(request)` for an HTTP response. For D1, use `app.fetch(request, {bindings: {databases: {DB: env.DB}}})`.

- [Run the Worker locally](../examples/sinatra-blog/README.md#run-the-worker-with-cf)
- [Connect D1](cloudflare-d1.md)

Each request gets its own Ruby execution state. Use D1 or another persistent service to keep data across requests.

### Reading HTTP bodies

By default, `app.fetch` reads the body before entering Rack. Set `bodyLimit` in bytes. If exceeded, the adapter cancels the stream and returns 413. Supply `onBodyTooLarge` to customize the response. The entire Rack input frame is limited to 1 MiB. Deferred header values count toward this limit when first read. To enforce a header size policy before any application code runs, check the request in the Worker before calling `app.fetch`.

- **Measure first.** With `{bodyLimit: 32768, measuredLength: true}`, the adapter sets `CONTENT_LENGTH` to the bytes received. The [blog](../examples/sinatra-blog/worker-runtime.mjs) uses this for forms after checking Access and Origin.
- **Read on demand.** With WasmGC and JSPI, `{bodyLimit: 32768, deferBody: true}` delays the read until Ruby needs the body. The adapter reads the whole stream once and reuses the bytes on `rewind`. This option is incompatible with `body` and `measuredLength`. Routes that ignore the body skip the size check. Without WasmGC or JSPI the adapter reads eagerly. Use the default mode when the limit must be enforced before any side effects.

## Connect an application-defined external service

For static AOT, register the Ruby class, WIT contract, JavaScript adapter and per-request binding in `CHIBURU_BUILD_OPTIONS.host_services`. The [Workers KV example](../validation/host-services/) exposes a text lookup as `Settings.get(key)`.

```sh
APP=validation/host-services/app.rb BUILD_DIR=build/settings \
  CHIBURU_BUILD_OPTIONS="$(cat validation/host-services/options.json)" rake static:release
```

In the [build options](../validation/host-services/options.json), `wit` and `adapter` take absolute paths or paths relative to the build working directory. Bind a KV namespace to `SETTINGS` in the Worker and pass it to `app.fetch(request, {bindings: {settings: env.SETTINGS}})`.

- The [WIT](../validation/host-services/kv.wit) world `host` imports one interface. Each operation uses types supported by static AOT and returns `result<T, string>`. Here `T` is `option<string>`.
- In a class method of the [registered Ruby class](../validation/host-services/settings.rb), call `__wit_get(key)` with an implicit receiver. Replace hyphens in the WIT operation name with underscores.
- The [self-contained JavaScript adapter](../validation/host-services/kv.mjs) exports a synchronous factory named `createKV`. It receives the value selected by `binding` and returns an object keyed by operation name. If an operation returns a Promise, set `async` to `true` and use a JSPI runtime.
- `{ok: null}` becomes Ruby `nil` and `{ok: ""}` stays an empty string. A service error such as `{err: "…"}` or a rejected Promise raises `RuntimeError`. Ruby code chooses which errors to rescue and which HTTP response to return.

Bindings stay with the RubyState of the current call. To [use a KV result in a D1 query](../validation/host-services/composed.rb), pass both `settings` and `databases` in the same `bindings` object. Register only trusted adapters because their code runs with the Worker's privileges.

### Receive rows as Ruby Hashes

The [directory example](../validation/host-services/directory.json) maps the `results` field returned by the [WIT operation](../validation/host-services/directory.wit) `search` to an array of Hashes. [Ruby](../validation/host-services/directory.rb) reads `people[0]["name"]`. The JS adapter still returns all fields of the public WIT record.

```json
{
  "row_maps": {
    "search": {"field": "results", "key": "label", "tag": "format",
               "variants": ["content", "enabled", null, "count"]},
    "messages": {"key": "language"}
  }
}
```

- Select one list per operation. Omit `field` for a direct list result. Each row is a record containing a single list of entries.
- Each entry starts with the `string` named by `key`. For a single value after the key, only the key name is needed, as in `messages`. Values can be `string`, `list<u8>`, `s64` or `bool`.
- For alternatives, put a `u8` after the key and name it in `tag`. Its value indexes `variants`. Here a `format` of 0 selects `content` and 2 gives Ruby `nil`. The constants `true` and `false` are also supported.
- The last entry for a key wins. Each row has its own Hash. Set `share_layout` to `false` to disable sharing column information during transfer while retaining the mapping.

## Troubleshoot a build

- If a gem cannot be loaded, check that you ran `bundle install` for the relevant Gemfile.
- If analysis reports an unloaded constant, check the registered file and load path. A standalone `PREPARED` image cannot resume initialization. Build from `APP` to enable lazy loading.
- If Ruby cannot read a header, check the CGI spelling and any explicit `request_field_names` restriction. The names for Content-Type and Content-Length are `CONTENT_TYPE` and `CONTENT_LENGTH`.
