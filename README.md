[日本語](README.ja.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/chiburu-logo-transparent-white.svg">
  <img src="docs/images/chiburu-logo-transparent-black.svg" alt="Chiburu" width="180">
</picture>

# Chiburu

**Focus on the edge, and let Ruby shine.**

Chiburu optimizes Ruby using application state and type information after initialization.
It removes unused methods, IREPs, and runtime features to make Ruby shine at the edge.

> Chiburu is under development. Public APIs and artifact formats can change.

## Features

- **Application shaped**: Select methods, IREPs, VM features, and Host handlers for each application.
- **Focus**: Save initialized state and retain only the work needed at run time.
- **Explicit boundary**: Separate Ruby processing from external resources with a small Host API.
- **Request-local execution**: Use a no-GC VM and do not share VM state between requests.

```mermaid
flowchart LR
  A["Ruby application"] --> B["Initialize to focus"]
  B --> C["Analyze types and reachability"]
  C --> D["Application VM"]
  D --> E["Worker or CLI"]
```

The VM is implemented in Rust `no_std` and runs mruby 4.0 RITE. It does not compile Ruby directly to Wasm instructions.

The name Chiburu comes from the Okinawan word *chiburuu* (tʃiburu), meaning “head.”

## What you can build

- Worker web applications with a small route DSL, Rack-style calls, JSON, Regexp, and Time
- Linux/macOS CLIs that need no Ruby, Node.js, or Wasm runtime

## First web application

Save this as `app.rb`:

```ruby
class App < Chiburu::App
  get "/hello/:name" do
    render "Hello, #{request.params["name"]}!\n",
      content_type: "text/plain; charset=utf-8"
  end
end

Chiburu.run(App.new)
```

```sh
nix develop
pnpm install --frozen-lockfile
rake build
rake dev
```

Open `http://127.0.0.1:3000/hello/Ada`. Use `pnpm exec wrangler deploy` to deploy to Cloudflare Workers. See [Web applications](docs/app.md) for details.

You can also provide a Rack-style `call(env)`:

```ruby
class App
  def call(env)
    [200, {"content-type" => "text/plain"}, ["Hello, Chiburu!\n"]]
  end
end


app = App.new
Chiburu.focus
Chiburu.run(app)
```

## First CLI

```sh
CHIBURU_APP=examples/cli/echo.rb rake build:cli
printf 'hello\n' | ./dist/cli/app
```

The output is `dist/cli/app`. CI can produce Intel, Apple Silicon, and Universal macOS binaries. See [CLI](docs/cli.md) for details.

## Documentation

| Goal | Guide |
|---|---|
| Check use cases and limits | [User guide](docs/usage.md) |
| Write routes, parameters, and responses | [Web applications](docs/app.md) |
| Use JSON, Regexp, Time, and Host resources | [Host resources](docs/host-backends.md) |
| Build a standalone CLI | [CLI](docs/cli.md) |
| Build, test, and deploy | [Development](docs/development.md) |
| Check the public API | [API](docs/api.md) |
| Place the focus boundary | [Focus](docs/focus.md) |
| Understand the runtime | [Architecture](docs/architecture.md) |
| Set memory limits | [VM configuration](docs/vm-configuration.md) |
| Check Ruby compatibility | [Compatibility](docs/whole-coverage.md) |
| Check licenses | [Notices](docs/notices.md) |
