[日本語](usage.ja.md)

# User guide

Chiburu is a Ruby runtime shaped for each use case. It builds web applications for Cloudflare Workers and standalone Linux CLIs.

## Good fits

- Small Web APIs and HTTP endpoints
- Workers with static routes and configuration
- Short transformations, validations, and response handlers
- CLIs based on standard input and output
- Workloads whose memory can be bounded at build time

Chiburu keeps the Ruby that the application uses instead of keeping a general-purpose runtime resident.

## Request flow

1. A Cloudflare Worker receives a `Request`.
2. The Host builds the Rack environment.
3. The Worker creates a fresh Wasm VM.
4. The VM reads the environment with `Host.read("rack://env")`.
5. Ruby runs `app.call(env)`.
6. Ruby writes the Rack response to the Host.
7. The Host returns a `Response`.
8. The VM is discarded with the request.

The Worker isolate and compiled `WebAssembly.Module` can be reused. Mutable Ruby VM state remains request-local.

## Rack entry point

An application has this form:

```ruby
class App
  def call(env)
    [200, {"content-type" => "text/plain"}, ["hello\n"]]
  end
end

app = App.new
Chiburu.focus
Chiburu.run(app)
```

`env` contains the HTTP method, path, query, server information, scheme, and request headers.
The response is `[status, headers, body]`.

Keep persistent state and external services in the Host. The Ruby VM stays focused on request-local work.

## Use focus

Place `Chiburu.focus` after application initialization.

```ruby
routes = build_routes
config = load_config

Chiburu.focus

Chiburu.run(App.new(routes, config))
```

The build uses the state before the focus point to reselect methods, IREPs, and runtime features needed afterward.
See [Focus](focus.md).

## Memory

The VM has no GC. String, Array, Hash, frame, stack, and other limits are selected at build time.
Smaller limits make a smaller application-shaped VM easier to build. Set them to the needs of the application.

See [VM configuration](vm-configuration.md).

## Current public scope

- Static `Chiburu::App` routes and Rack-style HTTP input and response
- Host integration for JSON, Regexp, and Time
- UTF-8-oriented String handling
- Selected Ruby core behavior measured against mruby 4.0
- Build-time runtime feature selection
- Two-phase specialization with focus
- Cloudflare Workers Host and Linux CLI

See [compatibility](whole-coverage.md) for detailed Ruby compatibility measurements.
