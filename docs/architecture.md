[日本語](architecture.ja.md)

# Architecture

Chiburu initializes the Ruby app at build time. It analyzes request handling from that state and produces Wasm and JavaScript for Cloudflare Workers.

## Build pipeline

Hello and the Articles API use the `static-aot` path shown below. Set `APP` and `BUILD_DIR` and run `rake static:release` from the repository root.

```mermaid
flowchart TD
    Source["Ruby source, gems and config.ru"]
    Source -->|mrbc| Code["RITE bytecode"]
    Code -->|Transpile to Ruby| Init["Initialize in CRuby's Ruby::Box"]
    Init -->|Classes, objects and methods| State["core.json + application.json"]
    State --> Snapshot["prepared.json"]
    Input["Request constraints"] --> Snapshot
    Snapshot --> Analyze["Symbolically execute call in Rust"]
    Analyze --> Plan["Plan — expressions, branches and effects"]
    Plan --> Emit["Wasm generation and optimization"]
    Emit --> App["app.wasm"]
    Host["Host bindings and WIT contracts"] --> JS["app.mjs"]
    JS --> Release["static/release/"]
    App --> Release
```

Chiburu compiles Ruby files with `mrbc` and translates the linked bytecode into Ruby for initialization in `Ruby::Box`. The build saves the shared core in `core.json` and the initialized app in `application.json`. Preparing `prepared.json` combines those inputs with request constraints. The build can reuse the core when only application code changes.

The analyzer accounts for inputs that arrive with each request, such as the HTTP method or path. It generates Wasm to handle those inputs.

The build writes release files to `BUILD_DIR/static/release/`. `app.wasm` runs the app logic, `app.mjs` connects the Worker to Wasm, and `release.json` records the chosen execution mode and other build details.

See [How Chiburu uses mruby](mruby.md) for how the build brings together the Gemfile and Ruby source and passes initialized state to Rust.

[Type analysis for request handling](type-analysis.md) explains how Rust uses initialized state and input constraints to decide what stays in Wasm.

## What the compiler can decide at build time

Consider the path through `ArticlesAPI#unmatched` in the [Articles API](../examples/articles-api/app.rb) for methods other than GET and HEAD. Initialization binds `COLLECTION` to `"/api/articles"`. The [input contract](../examples/articles-api/build-options.json) guarantees that `PATH_INFO` is a UTF-8 string.

```ruby
path = env["PATH_INFO"]
return json_error(405, "method_not_allowed", "GET, HEAD, POST") if path == COLLECTION
```

```mermaid
flowchart TD
    Known["Constant from initialization"] -->|Known string| Compare["path == COLLECTION"]
    Field["Input contract for PATH_INFO"] -->|String with unknown contents| Compare
    Compare --> Test{"Do path facts determine the result?"}
    Test -->|Yes| One["Follow the feasible path"]
    Test -->|No| Both["Keep the test and branch in the Plan"]
    Both -->|Equal| Reject["Return 405"]
    Both -->|Different| Detail["Check the detail path"]
```

[World::lookup](../src/world.rs) looks up the method definitions captured at initialization. If the [intrinsic checks](../src/admission.rs) pass, the compiler can choose how to compare strings at build time. Whether it can predict the outcome is a separate question. When earlier conditions leave both outcomes possible, [symbolic execution](../src/symbolic.rs) explores both paths and records the test in the [Plan](../src/plan.rs) for each request to evaluate.

## Wasm generation and deployment size

Chiburu turns the request handling plan into Wasm functions. For example, different argument types can produce several functions for one Ruby method. The compiler merges identical bodies. When only constants or other operands differ, it checks whether passing those values as arguments would save space.

```mermaid
flowchart TD
    Plan["Plan"] -->|lower| AST["Per-function wast AST"]
    AST -->|Resolve names| Ops["Instructions with numeric indices"]
    Ops --> Share["Constant folding and function sharing"]
    Share -->|Standard ReleasePlan| Final["Local coalescing and branch optimization"]
    Share -->|With Binaryen| File["application.wasm"]
    File -->|wasm-opt| Candidates["Optimized candidates"]
    File -->|Original| Trial["Compact each candidate in memory"]
    Candidates --> Trial
    Trial -->|Selected instructions| Final
    Final -->|Check globals and interfaces| Deploy["app.wasm"]
```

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
sequenceDiagram
    participant C as Client
    participant H as Worker / app.mjs
    participant W as app.wasm
    participant D as D1
    C->>H: HTTP request
    alt WasmGC (default)
        H->>W: Allocate state on the shared instance with new_request
    else Linear memory
        H->>W: Create a request-local instance
    end
    H->>W: Pass Rack inputs
    W->>W: Run compiled call logic
    opt Database access
        W->>H: Request a query via WIT
        H->>D: SQL
        D-->>H: Result
        H-->>W: Pass the result back
    end
    W->>W: Check the size of the full response in bytes
    opt Body includes text held by JavaScript
        W-->>H: Text references and insertion points
    end
    W-->>H: Status, headers and remaining bytes
    H-->>C: HTTP response
```

Modules that use string builtins resolve `wasm:js-string` and string constants [at compile time](development.md#host-strings). Concatenation can keep intermediate strings as Wasm `externref` values.

With [WasmGC instance sharing](development.md#wasmgc-instance-sharing), enabled by default for standalone static AOT apps, the [compiler](../src/wasm_compact/request_gc.rs) adds a struct reference parameter to functions that use request state and to their callers. The [host](../build/request_gc.mjs) shares one instance and creates a fresh struct for each call. The struct holds the allocation cursor, a byte array, [typed fields for JS strings](strings.md#storing-text-in-wasmgc) and a reference to the request's services. Standard builtins keep their original signatures. Each suspended call retains its own reference, so D1 operations can resume in any order.

The WasmGC emitter registers only the function signatures used after adding the request parameter. Multi-value blocks use the same type index space. Reads and writes in the packed array share checked accessors using the offset recorded on each instruction. For frequent operations such as reading a string header’s length, the emitter assigns a short function index to an accessor with that offset fixed.

The app receives input through `call(env)` and returns a Rack response. When the app uses D1, JavaScript makes the database call and passes the result back to Wasm.

With linear memory, the Worker reuses the compiled Wasm module. The [host binding](../compiler/ruby/host/binding.mjs) resolves import names and WIT argument order once per module. Each request binds its own services and gets a fresh Wasm instance and [text reference table](strings.md).

- [Web applications](app.md)
- [Cloudflare D1](cloudflare-d1.md)
- [Inspect build stages](development.md#inspect-build-stages)
