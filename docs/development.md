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
| Wasm optimization and control flow joins | `rake check:optimizer` |
| Articles API and Sinatra blog release builds and HTTP responses | `rake check:box_sinatra` |

Run `check:box_sinatra` separately from `check:regressions`.

## Inspect build stages

See [Architecture](architecture.md#build-pipeline) for the inputs and outputs of each stage.

| Command | Output |
| --- | --- |
| `rake app:prepare` | `BUILD_DIR/app-prepare/manifest.json`, listing files produced by preprocessing such as ERB expansion. |
| `rake prepare` | `BUILD_DIR/prepared.json`, containing initialized state and analysis inputs. |
| `rake static:release` | `BUILD_DIR/static/release/`, containing the Wasm and JavaScript to deploy. |

Set `APP` and `BUILD_DIR` for these commands. See also the [Ruby compiler layout](ruby-compiler-layout.md).

## Host strings

[Ruby string architecture](strings.md) describes how the compiler and runtime choose between JS references and Wasm bytes, check validity and build HTTP responses. Deploy `app.wasm` and `app.mjs` from the same build because they share the private `chiburu:text/v2` interface.

The generated `instantiate(bytes)` in `app.mjs` enables WebAssembly JavaScript String Builtins and string constants when needed. If you compile and reuse the module yourself, enable both at compile time.

```js
const module = await WebAssembly.compile(bytes, {
  builtins: ["js-string"],
  importedStringConstants: "wasm:js/string-constants",
});
const app = await instantiate(module);
```

For Wasm imported as an ES module in Cloudflare Workers, enable `wasm_esm_integration_builtins` as in the [example configuration](../examples/hello/cloudflare.config.ts). To target an engine without these builtins, set `CHIBURU_JS_STRINGS=0` at build time to use byte strings only.

`rake check:host_strings` compares both the JS reference and byte-only configurations with CRuby. For the JS configuration it also checks which operations materialize bytes in Wasm.
