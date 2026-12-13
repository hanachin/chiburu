[日本語](architecture.ja.md)

# Architecture

Chiburu initializes the Ruby app at build time. It analyzes request handling from that state and produces Wasm and JavaScript for Cloudflare Workers.

## Build pipeline

Hello and the Articles API use the `static-aot` path shown below. Set `APP` and `BUILD_DIR` and run `rake static:release` from the repository root.

```mermaid
flowchart TD
    Source["Ruby source, config.ru, and gems"]
    Settings["Build settings"]
    Capture["Preprocess, compile to bytecode, and initialize"]
    Prepared["prepared.json"]
    Analyze["Analyze request handling in Rust"]
    Plan["Plan for runtime operations"]
    Emit["Generate, shrink, and validate Wasm"]
    Package["Package the release"]
    Host["WIT contracts and host code"]
    Wasm["app.wasm"]
    JavaScript["app.mjs"]
    Manifest["release.json"]

    Source --> Capture
    Settings --> Capture
    Capture -->|"Routes, constants, and initialized values"| Prepared
    Settings -->|"Request input constraints"| Prepared
    Prepared --> Analyze --> Plan --> Emit --> Package
    Host --> Package
    Package --> Wasm
    Package --> JavaScript
    Package --> Manifest
```

Chiburu compiles Ruby files with `mrbc` and translates the linked bytecode into Ruby for initialization in `Ruby::Box`. The build saves the shared core in `core.json` and the initialized app in `application.json`. Preparing `prepared.json` combines those inputs with request constraints. The build can reuse the core when only application code changes.

The analyzer accounts for inputs that arrive with each request, such as the HTTP method or path. It generates Wasm to handle those inputs.

The build writes release files to `BUILD_DIR/static/release/`. `app.wasm` runs the app logic, `app.mjs` connects the Worker to Wasm, and `release.json` records the chosen execution mode and other build details.

See [How Chiburu uses mruby](mruby.md) for how the build brings together the Gemfile and Ruby source and passes initialized state to Rust.

## Request handling in the Worker

```mermaid
flowchart TD
    Request["HTTP request"]
    Worker["Worker and app.mjs"]
    Wasm["Request-local app.wasm instance"]
    Rack["Ruby Rack app"]
    D1["Cloudflare D1"]
    Response["HTTP response"]

    Request --> Worker
    Worker -->|"Rack input"| Wasm
    Wasm --> Rack
    Rack -->|"Response and any D1 calls"| Wasm
    Wasm <-->|"D1 calls and results via WIT"| Worker
    Worker <-->|"SQL and results"| D1
    Wasm -->|"Status, headers, and body"| Worker
    Worker --> Response
```

JavaScript reuses the compiled Wasm module and creates an instance for each request. The app receives input through `call(env)` and returns a Rack response. When the app uses D1, JavaScript makes the database call and passes the result back to Wasm.

- [Web applications](app.md)
- [Cloudflare D1](cloudflare-d1.md)
- [Inspect build stages](development.md#inspect-build-stages)
