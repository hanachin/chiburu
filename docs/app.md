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

```sh
APP="$PWD/app.rb" BUILD_DIR="$PWD/build/my-app" rake static:release
```

The build writes release files to `build/my-app/static/release/`. Use `app.wasm` and `app.mjs` from the same build.

## Use gems or Sinatra

For a Rack app with a `config.ru`, set `APP` to that file. Install the app's gems with Bundler. If the Gemfile is in a different directory from the entry point, set `capture.gemfile` in `CHIBURU_BUILD_OPTIONS`.

Declare routes and filters with Sinatra’s `get`, `post`, and `before`, as in the [blog example](../examples/sinatra-blog/app.rb). Sinatra runs these declarations at build time. Chiburu uses the registered routes and filters to analyze request handling. Path matching and extraction of named parameters happen on each request.

Both examples disable sessions and load `chiburu/rack` and `chiburu/sinatra` in `config.ru` when building with Chiburu. The [blog](../examples/sinatra-blog/app.rb) loads its template engine and sets the views directory. Chiburu discovers the files and local names while analyzing the handlers.

- [Articles API config.ru](../examples/articles-api/config.ru)
- [Sinatra blog config.ru](../examples/sinatra-blog/config.ru)
- [Use ERB views](../examples/sinatra-blog/README.md#erb-views)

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
    puts JSON.generate(capture: {
      gemfile: ARGV.fetch(0),
      preload_constants: ["Rack::Multipart"],
      environment: {"APP_ENV" => "production", "RACK_ENV" => "production"}
    })
  ' "$app_dir/Gemfile")" \
  rake static:release
```

## Run on Cloudflare Workers

In your Worker, pass the Wasm module to `instantiate` from the generated `app.mjs`. Call `app.fetch(request)` for an HTTP response. For D1, use `app.fetch(request, {bindings: {databases: {DB: env.DB}}})`.

- [Run the Worker locally](../examples/sinatra-blog/README.md#run-the-worker-with-cf)
- [Connect D1](cloudflare-d1.md)

Each request gets its own Ruby execution state. Use D1 or another persistent service to keep data across requests.

### Reading HTTP bodies

By default, `app.fetch` reads the body before entering Rack. Set `bodyLimit` in bytes. If exceeded, the adapter cancels the stream and returns 413. Supply `onBodyTooLarge` to customize the response. The entire Rack input frame is limited to 1 MiB.

- **Measure first.** With `{bodyLimit: 32768, measuredLength: true}`, the adapter sets `CONTENT_LENGTH` to the bytes received. The [blog](../examples/sinatra-blog/worker-runtime.mjs) uses this for forms after checking Access and Origin.
- **Read on demand.** With WasmGC and JSPI, `{bodyLimit: 32768, deferBody: true}` delays the read until Ruby needs the body. The adapter reads the whole stream once and reuses the bytes on `rewind`. This option is incompatible with `body` and `measuredLength`. Routes that ignore the body skip the size check. Without WasmGC or JSPI the adapter reads eagerly. Use the default mode when the limit must be enforced before any side effects.

## Troubleshoot a build

- If a gem cannot be loaded, check that you ran `bundle install` for the relevant Gemfile.
- If static analysis reports an unloaded constant, check the name and file in the diagnostic. Add constants that can be loaded at build time to `capture.preload_constants`.
- If Ruby cannot read a header, check that the `request_field_names` allowlist includes its CGI name, such as `HTTP_IF_NONE_MATCH`. The names for Content-Type and Content-Length are `CONTENT_TYPE` and `CONTENT_LENGTH`.
