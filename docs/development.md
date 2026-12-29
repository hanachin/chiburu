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
| Relinking, predicate recompilation, symbolic execution from checkpoints, reanalysis and recapture | `rake check:incremental` |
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

### Rebuild Wasm after source edits

`rake static:edit` keeps the compiler process alive for local checks. After [installing the blog dependencies](../examples/sinatra-blog/README.md#build), run this from the repository root.

```sh
APP="$PWD/examples/sinatra-blog/config.ru" BUILD_DIR="$PWD/examples/sinatra-blog/build" \
  CHIBURU_URI_HOST=1 CHIBURU_BUILD_OPTIONS="$(ruby -r./validation/native_release \
    -e 'puts JSON.generate(NativeReleaseCheck.options("sinatra-blog"))')" \
  rake static:edit
```

The first build initializes the application, analyzes it and generates Wasm. Once you see `chiburu.edit ready`, edit the heading in `views/index.erb`, save and press Enter in that terminal. Each line on stdin triggers one update. EOF ends the session. Reload the output in another terminal to check the result.

```sh
node validation/check_sinatra_blog.mjs examples/sinatra-blog/build/incremental/static/release
```

| Event | Action |
| --- | --- |
| `unchanged` | File contents and the results of observed path predicates are unchanged. |
| `relinked` | Recompile an edited Ruby unit or rerun the affected template generator. If only parameter values changed, update string imports in the Wasm. |
| `recompiled` | Symbolically execute the edited conditions and replace their Wasm function bodies. |
| `resumed` | Restore the inputs to an edited method or block and repeat symbolic execution along the affected paths. |
| `reanalyze` | A reuse assumption or the structure of a generated method changed. Reuse captured images and run analysis and code generation again. |
| `rebuild` | A change to initialization, the input set or the order of lazy loads requires a fresh process. Wait for the next `ready`. |
| `invalid` | The edited Ruby unit failed to compile. The last output stays available. Fix the error and press Enter again. |

For example, change `inserted.changes == 0` to `inserted.changes < 1` in the blog's `app.rb`. The compiler can reuse the code that reads the insert result and builds the error response. Changing `text.bytesize <= max_bytes` in `valid_field?` to `text.bytesize + 1 <= max_bytes` rejects a field exactly at the limit. Undo that edit before running the check above, which expects success at the original limit.

You can also add calls and writes. For example, insert `headers "x-edited" => "yes"` just before `redirect path, 303` in the blog. Only successful submissions should carry the new response header.

The Rust process keeps the initial control graph and snapshots of the stack, heap and types at editable calls. Each revision starts from that baseline. Symbolic execution resumes at the affected calls and follows exception paths as well. New blocks can capture locals created inside the edited method. Changing which variables a block captures from an older frame can require a fresh capture. Undoing an edit can reuse the original Wasm when the compiler inputs match.

Resuming inside a body requires an identical instruction prefix and operands, a single entry into the changed suffix and all registers needed by the new code. Otherwise the compiler can resume at the call. Changes to definitions installed during initialization, method signatures or observed source locations can require a new analysis or capture.

When several methods change together, the compiler can still resume inside methods on independent paths. Adding a line above another route can also move its backtrace frames. The compiler can use the new source map to update the file and line in backtrace frames passed to a compiled call. If Ruby inspected the location during analysis, the affected code can require reanalysis.

After the edit, the compiler checks saved points in the method and its callers. It compares the remaining instructions and source locations, live values, reachable objects and exception contexts. If a branch merge loses a fact such as the result of a type check, the compiler can use the fact established at entry when every path from the edit checkpoint to the merge is read-only. A matching path can rejoin the original graph if it makes no further calls to edited bodies. Calls emitted in the changed section still run. For example, changing an argument to a database write can leave the response path reusable once the code has consumed the result. A new header changes an input to that path, so analysis continues while the difference is observable.

`resumed` means symbolic execution could restart before the edit. To check whether it also reused the continuation, start the compiler with `CHIBURU_EDIT_TRACE=1`. Each `edit rejoin` line in `build/incremental/static/compile.log` identifies an instruction and its destination in the original graph.

For example, inserting `title.bytesize;` in the post route and ignoring the result can leave every path at its original continuation. If the compiler proves that no observable action remains and the continuation cannot read the new snapshots, it reuses the original Wasm. Look for `edit wasm original graph` in the log. The build updates the input digest and analysis record and links the current literal values.

The editor also keeps the most recently generated unlinked package. If you return to the original graph and then redo the same edit, the compiler checks the inputs, file dependencies and edit records. An exact match lets it skip symbolic execution and validate and relink the saved package.

During Wasm generation the editor retains the initial syntax trees of small functions. When their typed instructions match, it copies the instructions and reference positions and binds literal addresses using the new layout. It discards large syntax trees and retains a compact, exact record of function order, instructions and operands for module comparisons. The request entry and the control flow at every incoming call determine whether a proof that a function runs at most once remains valid. After resolving names, the assembler can reuse a body layout when its encoded instructions, local declarations and parameter types match. If only string imports and data payloads change, it can relink those sections directly. The final module still passes through request isolation and Wasm validation.

With `CHIBURU_EDIT_TRACE=1`, the log reports reused and total counts for `edit wasm fragments`, `edit wasm proofs` and `edit wasm layouts`. The two proof counts correspond to expression placement and temporary transport. `edit wasm relinked literals` means the assembler reused the code section.

The first build treats selected UTF-8 literals and integer arguments as unknown values. For eligible integer comparisons, callers see only a Boolean result, so the compiler analyzes both branches. On an edit it compares the mrbc instructions. It can recompile just the expression if the input producers, control-flow joins, surrounding instructions and their source lines still agree.

- A condition takes two integers. Edits may combine integer literals, `+`, `-`, `*`, `==`, `<`, `<=`, `>`, `>=` and short-circuit `&&` and `||` using those inputs. Every call must use the built-in methods, and every intermediate value must stay in the supported integer range.
- Each expression is limited to 64 instructions. Several conditions in one method can change together, with at most one changing length. New reads, writes or exception paths require analysis of the surrounding code. Edits to bodies executed during initialization or code generation require a fresh capture.

A static regexp literal following an edited condition can move to a different column if the literal text, order and source line are unchanged. Editing the regexp itself requires a new capture.

During reanalysis, the compiler restores each saved image only when the corresponding load is requested again. Reuse lasts for one session. Restart the task after changing compiler code or build settings.

This task targets static AOT with WasmGC and JavaScript String Builtins. It retains Wasm validation and request isolation, skips some size optimizations and leaves JavaScript unminified. Local files can be larger than deployment builds. Local output goes to `BUILD_DIR/incremental/static/release/`. For deployment, run `rake static:release` to build `BUILD_DIR/static/release/`. The blog Worker imports the deployment build.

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
