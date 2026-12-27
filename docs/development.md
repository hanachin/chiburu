[日本語](development.ja.md)

# Development and validation

This guide covers changes to Chiburu itself. For application builds, see [Web applications](app.md).

## Run regression checks

Run from the repository root.

```sh
nix develop .#validation
pnpm install --frozen-lockfile
rake check:regressions
```

The task checks Ruby language features, Rack input and output, JSON, Cloudflare D1, and Access. List individual tasks with `rake -T check`.

Source builds use CRuby 4.0’s experimental `Ruby::Box` feature. The Nix development shell sets `RUBY_BOX=1`. If you invoke the compiler directly from Ruby, set it before starting the process.

| Behavior | Task |
| --- | --- |
| File loading, initialization, and IR capture | `rake check:file_bodies check:native_rite` |
| Dynamically defined methods in Wasm compared with CRuby | `rake check:core` |
| C extensions and their Wasm implementations | `rake check:extension_adapters` |
| Query decoding compared with Rack, GET and Ruby blocks consuming pairs | `rake check:query_host` |
| Polymorphic form and JSON values and method override compared with CRuby | `rake check:polymorphic_dispatch` |
| Rack form parsing, deferred transfer and rewinding of `rack.input` | `rake check:multipart_host` |
| [Delegated header reads, string loops and method forwarding](../validation/request-delegates/check.rb) | `rake check:request_delegates` |
| Wasm optimization and control flow joins | `rake check:optimizer` |
| Check optimization rules on bounded inputs | `rake 'check:tlc[optimizations]'` |
| Prove cost properties under explicit assumptions | `rake check:tlaps` |
| Articles API and Sinatra blog release builds and HTTP responses | `rake check:box_sinatra` |
| Release builds and HTTP responses for both apps with `request_field_names` omitted | `rake check:sinatra_open_headers` |
| Worker startup, Wasm instance sharing and request isolation | `rake check:request_gc` |

Run `check:box_sinatra`, `check:sinatra_open_headers`, `check:request_gc`, `check:tlc` and `check:tlaps` separately from `check:regressions`. The last task requires a separate TLAPS installation. [Optimization trade-offs](optimization-models.md) shows how to check one rule and read the result.

## Inspect build stages

See [Architecture](architecture.md#build-pipeline) for the inputs and outputs of each stage.

| Command | Output |
| --- | --- |
| `rake app:prepare` | `BUILD_DIR/app-prepare/manifest.json`, identifying the entry point and the Rack wrapper generated for a `.ru` file. |
| `rake prepare` | `BUILD_DIR/prepared.json`, containing initialized state and analysis inputs. |
| `rake static:release` | `BUILD_DIR/static/release/`, containing the Wasm and JavaScript to deploy. |

Set `APP` and `BUILD_DIR` for these commands. See also the [Ruby compiler layout](ruby-compiler-layout.md).

## Host strings

[Ruby string architecture](strings.md) describes how the compiler and runtime choose between JS references and Wasm bytes, check validity and build HTTP responses. Deploy `app.wasm` and `app.mjs` from the same build because they share a private interface for request state and string transfers.

The generated `instantiate(bytes)` in `app.mjs` enables WebAssembly JavaScript String Builtins and string constants when needed. If you compile and reuse the module yourself, enable both at compile time.

```js
const module = await WebAssembly.compile(bytes, {
  builtins: ["js-string"],
  importedStringConstants: "wasm:js/string-constants",
});
const app = await instantiate(module);
```

For Wasm imported as an ES module in Cloudflare Workers, enable `wasm_esm_integration_builtins` as in the [example configuration](../examples/hello/cloudflare.config.ts). To target an engine without these builtins, set `CHIBURU_JS_STRINGS=0` at build time to use byte strings only.

`rake check:host_strings` compares three builds with CRuby. It covers the default build and the linear-memory builds with and without JS references. For both builds using references it also checks which operations materialize bytes in Wasm.

## WasmGC instance sharing

`rake static:release` targets WasmGC by default for standalone `static-aot` apps. Pass the same `WebAssembly.Module` to the generated adapter's `instantiate` function to share one instance even across different service bindings. When starting with bytes, reuse the returned app.

This configuration uses no linear memory or mutable globals. The generated JS creates a [RubyState](architecture.md#ruby-execution-state-and-host-bindings) for each Rack call and passes the service binding separately. Ruby objects live at offsets within a private GC array allocated for each request. JS strings live in [per-request GC fields](strings.md#storing-text-in-wasmgc) as `externref` values. Use the same compilation options for String Builtins and string constants as above. Add `CHIBURU_JS_STRINGS=0` for a shared instance using only byte strings. Both configurations copy bytes across the host boundary and when growing the array.

In `release.json`, `request_storage` is `wasm-gc` and `mutable_globals` is empty. The `host_operations` list covers all WIT operations. The `external_operations` list identifies those that access external services. The `library_operations` list covers operations on the supplied data. The default D1 binding and multipart parser require JSPI.

Run `rake check:request_gc` to verify in workerd that the Articles API Worker creates one instance before the first `fetch` and uses a distinct RubyState for each concurrent request. The task also tests resuming suspended D1 calls out of order and keeping Access identities separate in the Sinatra blog.

For engines without WasmGC, set `CHIBURU_REQUEST_GC=0` when building. This selects linear memory and one instance per request. The `CHIBURU_JS_STRINGS` setting is independent. Builds that integrate with the VM retain linear memory. Set `CHIBURU_REQUEST_GC=1` explicitly to reject builds that require an incompatible execution mode.
