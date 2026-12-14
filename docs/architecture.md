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

[Type analysis for request handling](type-analysis.md) explains how Rust uses initialized state and input constraints to decide what stays in Wasm.

## Wasm generation and deployment size

Chiburu turns the request handling plan into Wasm functions. For example, different argument types can produce several functions for one Ruby method. The compiler merges identical bodies. When only constants or other operands differ, it checks whether passing those values as arguments would save space.

### Generating instructions

The `lower` function in [src/wasm.rs](../src/wasm.rs) builds a `wast` abstract syntax tree (AST) for each function. For common instruction sequences, the macro in [compiler/wasm-templates/](../compiler/wasm-templates/) expands templates into Rust instruction constructors when the compiler itself is built.

[src/wasm_commands.rs](../src/wasm_commands.rs) records the positions of calls, variable references, and control instructions as it emits them. [src/function_locals.rs](../src/function_locals.rs) removes unreachable functions and unused locals. [src/wasm_temporaries/](../src/wasm_temporaries/) uses the call graph to decide where to store expression results.

### Sharing functions and comparing sizes

After name resolution, [resolved.rs](../src/wasm_compact/resolved.rs) converts the AST to instructions with numeric indices. [generated.rs](../src/wasm_compact/generated.rs) folds constants, merges identical functions, inlines calls, and removes unused arguments. [families.rs](../src/wasm_compact/families.rs) compares ways to share code across specializations.

[src/wasm_compact/](../src/wasm_compact/) retains instructions, branch targets, locals, and encoded fragments for each function. Candidates share unchanged functions. Rewrites update instruction offsets in the affected regions. Size comparisons account for variable-length integers and section lengths.

### Selecting the deployment module

In a standard static build, `ReleasePlan` carries the generated instructions through local coalescing and branch optimization. When Binaryen is enabled, Chiburu optimizes the original module and each `wasm-opt` candidate in Rust and compares their sizes. Each candidate retains its decoded instructions so the compiler can continue optimizing the selected module in memory.

Before deployment, Chiburu checks the mutable runtime globals and removes their marker exports. The build validates the Wasm module and checks the imports and exports that connect it to the host.

| What to inspect | Path relative to `BUILD_DIR` |
| --- | --- |
| Generated functions and locals | `emission_optimization` and `function_locals` in `static/compiled/manifest.json` |
| Optimization candidates and decisions | `static/compiled/app.compaction.json` |
| Intermediate module used for interface checks | `static/compiled/application.wasm` |
| Module deployed to the Worker | `static/release/app.wasm` |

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
