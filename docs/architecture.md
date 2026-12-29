[日本語](architecture.ja.md)

# Architecture

Chiburu initializes the Ruby app at build time. It analyzes the registered entry from that state and produces Wasm and JavaScript for Cloudflare Workers or browsers.

## Build pipeline

Hello, the Articles API, the Sinatra blog and the WANI escaping and splitting examples use the `static-aot` path shown below. Set `APP` and `BUILD_DIR` and run `rake static:release` from the repository root.

```mermaid
flowchart TD
    Source["Ruby source, gems and config.ru"]
    Source -->|mrbc| Code["RITE bytecode"]
    Code -->|Transpile to Ruby| Init["Initialize in CRuby's Ruby::Box"]
    Init -->|Classes, objects and methods| State["core.json + application.json"]
    State --> Snapshot["prepared.json"]
    Input["Entry constraints"] --> Snapshot
    Snapshot -->|Chiburu.run| Rack["Invoke call with a Rack environment"]
    Snapshot -->|Chiburu.export| Text["Invoke the block with one UTF-8 string"]
    Rack --> Analyze["Symbolic execution in Rust"]
    Text --> Analyze
    Analyze -->|Load a registered feature| Init
    Init -.->|Fork when needed| Generator["Run the Ruby generator"]
    Analyze -.->|Known arguments and hash keys| Generator
    Files["Application data files"] -.-> Generator
    Generator -.->|Generated method via mrbc| Analyze
    Analyze --> Plan["Plan — expressions, branches and effects"]
    Plan --> Emit["Wasm generation and optimization"]
    Emit --> App["app.wasm"]
    Host["Host bindings and WIT contracts"] --> JS["app.mjs"]
    JS --> Release["static/release/"]
    App --> Release
```

Chiburu compiles Ruby files with `mrbc` and translates the linked bytecode into Ruby for initialization in `Ruby::Box`. The build saves the shared core in `core.json` and the initialized app in `application.json`. Preparing `prepared.json` combines those inputs with entry constraints. The build can reuse the core when only application code changes.

The static build checks instruction format and order, function IDs and child references before passing the snapshot to the Rust analyzer. Only Ruby consumers of the indexed IR need the per-instruction index and dependency hashes.

[Entry validation](../src/application.rs) checks the saved objects and Ruby core classes. For `Chiburu.run`, it also checks the Rack adapter. Request fields such as method and path become runtime inputs. For `Chiburu.export`, it restores the block’s `self` and captured locals and supplies one string at runtime.

Both entries share symbolic execution, specialization and Wasm generation. At the outermost return, the entry contract determines whether to produce a Rack response or a string for JS. The [WANI example](../examples/wani) builds the same Ruby method separately through each entry and compares the results.

When analysis reads a constant registered with `autoload`, or a generator calls `require` for that feature, the [build driver](../compiler/ruby/build/pipeline.rb) [resumes initialization in the original Box](../compiler/ruby/capture/project_capture.rb). It compiles any new sources with `mrbc`. When a later build needs a live Box, the driver replays the saved load order. It walks the graph after each load to reproduce object IDs and links the final image once.

Even an interrupted pass can report [the fields and request environment keys a method reads or writes](../src/load_hints.rs). After a load, the [linker](../compiler/ruby/capture/load_dependencies.rb) follows recorded calls back from changed definitions and discards affected requirements. The [linker](../compiler/ruby/capture/native_release.rb) derives stable object IDs from Box identities and assigns separate IDs to objects it creates itself. It checks both array identity and element references.

The analyzer uses the remaining requirements and candidate method boundaries to start checking types and effects from the updated entry point. For exceptions stored in the request environment, the analyzer assigns fresh tags from the recorded class and cause shapes. When only a template changes and the image and compiler settings stay the same, the analyzer starts with the saved candidates.

The analyzer keeps [bytecode analysis](../src/machine/capture.rs) for each method and block. Moving an unchanged record within the RITE file preserves its control flow and basic block operations. Changing a nested block invalidates its ancestors’ register liveness because the block may capture different variables.

[Effect-free call results](../src/pure_summaries/capture.rs) can survive changes in specialization order when the call signature and observed inputs still match. Callers inherit the dependencies even if the call folds to a constant.

Within one build, the analyzer also keeps [completed method bodies](../src/recursive_methods/restart.rs) in memory. Suppose a constant read triggers a load after a recursive method has converged. When the analyzer reaches the same call again, it checks [the definitions and objects the method read](../src/load_hints/inputs.rs) against the updated image. This includes unsuccessful method and constant lookups. It also checks argument representations, heap facts and the assumptions used to specialize the call.

An extra file can move a method within the linked bytecode. The analyzer [matches definitions](../src/load_hints/links.rs) by method entry and child block position, then compares instructions, lexical scope, fixed calls and source sites such as `defined?`. A change in numbering alone leaves the proof intact. [Methods generated during initialization](../compiler/ruby/capture/native_release.rb) share a logical source path for the lifetime of the capture. Recompiling them in a different temporary directory preserves the identity of a query at the same offset. The analyzer still checks the query operands and the lookup result.

An earlier call can also move the specialized functions and their expressions. The analyzer [translates private references](../src/recursive_methods/restart/relocate.rs) relative to the first formal and function. It matches shared expressions such as the request body by operation, operands and storage facts. An earlier callee must already have been verified and installed in this pass. The analyzer [stages the new expressions](../src/expr/relocate.rs) and verifies the call graph before publishing the group.

The analyzer reanalyzes a group if a definition is ambiguous, a caller value has no verified counterpart or the group depends on a generator. Changes to host row contracts restart the analyzer. Method bodies do not persist across builds.

A generator may rescue `LoadError` and try another implementation. The driver checks the instructions and the actual loads up to the failure. If a missing dependency follows only string literals and requests for already loaded features, the driver reruns just the generator to find its next candidate. Writes or exception handlers in the failed file require rechecking the app with any partial effects.

The dotted edges show [partial evaluation of generators](mruby.md#partial-evaluation-of-generators). In the blog, the analyzer discovers which views to compile as it follows the routes. The build records the files read by the generator. Only the generated methods need the article data and layout blocks that arrive at runtime.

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

The [scheduler](type-analysis.md#when-to-resume-a-path) holds early arrivals at a join. It can also collect inputs before expanding a conditional in a method reached from distinct sends. Paths that the remaining code cannot distinguish share one analysis of that code. When values differ, each path can sometimes pass its own values as arguments to a shared continuation.

Across a method call, the analyzer also checks which values the callee needs. For example, if a delegate always overwrites `@status` before reading it, callers with different initial values may share a function. [Type analysis at method boundaries](type-analysis.md#what-a-method-needs-from-its-caller) traces reads and writes back through receivers and arguments to decide when callers can reuse a body.

## Wasm generation and deployment size

Chiburu turns the request handling plan into Wasm functions. For example, different argument types can produce several functions for one Ruby method. The compiler merges identical bodies. When only constants or other operands differ, it checks whether passing those values as arguments would save space.

A method that reads the request environment can have many branches in a single specialization. To limit the size of the function the engine compiles at once, Chiburu [partitions large acyclic graphs](../src/cfg_structure.rs) into regions with one entry each. [Calls across regions](../src/recursive_wasm.rs) forward the original arguments and return the next region's result or exception. This partitioning skips bodies with loops and recursive functions that must restore temporaries on return.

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

For example, the two arms of a branch may reach a shared continuation through different functions. [Call path analysis](../src/wasm_temporaries/request_paths.rs) can prove that a request enters the continuation at most once. An expression evaluated only once in that continuation needs no cache. A temporary read and written entirely within the continuation can also live there, saving both callers the cost of passing it.

Shared continuations normally use Wasm parameters and results. The 1,000-parameter limit includes room for the `RubyState` and host references. [Temporary transport](../src/wasm_temporaries/transfer.rs) places only the extra i32 values beyond the parameter or result limit in request storage. The caller writes them immediately before a call and the callee reads them into locals on entry. Results travel in reverse at return. Nested calls can reuse this space because no value stays there across a call. Its size depends on the widest transfer.

### Sharing functions and comparing sizes

After name resolution, [resolved.rs](../src/wasm_compact/resolved.rs) converts the AST to instructions with numeric indices. [generated.rs](../src/wasm_compact/generated.rs) folds constants, merges identical functions, inlines calls, and removes unused arguments. [families.rs](../src/wasm_compact/families.rs) compares ways to share code across specializations.

[src/wasm_compact/](../src/wasm_compact/) retains instructions, branch targets, locals, and encoded fragments for each function. Candidates share unchanged functions. Rewrites update instruction offsets in the affected regions. Size comparisons account for variable-length integers and section lengths.

When several `return` instructions return the same constants or several [branches](../src/wasm_compact/exits.rs) pass those constants to the same block, the compiler can emit those constants once at the exit. [Functions](../src/wasm_compact/variants.rs) that differ at a few integer literals or calls with identical signatures can share a body. A selector argument runs only the original branch, preserving writes and traps.

[Outlining](../src/wasm_compact/outline.rs) can also share a sequence of checks that produces a value on success and branches out on failure. The region must supply its own stack operands, and branches leaving it must carry no stack values. The helper returns the normal results, an exit tag and the locals needed by the continuations. Each caller restores the live locals before translating the tag back to its own branch target.

For example, moving repeated code into a shared function can save space. Each request that reaches one of those sites now pays for a call. [Optimization trade-offs](optimization-models.md) explains how to distinguish analysis work, deployment size and work per request.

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
    participant W as Worker
    participant A as Generated JS
    participant R as Ruby (WasmGC)
    participant D as D1
    W->>A: instantiate at isolate startup
    A->>R: Create the shared instance
    C->>W: HTTP request
    W->>W: Check authentication and Origin where required
    W->>A: app.fetch with Request and per-call bindings
    A->>R: new_ruby_state
    R-->>A: RubyState reference
    A->>R: wit_call with Rack input, state and host binding
    R->>R: Route and validate the request
    opt First lookup of a deferred header
        R->>A: request-header with key, lookup mode and RubyState
        A-->>R: Return presence or value synchronously
    end
    opt deferBody enabled and the route needs the body
        R->>A: fetch-body with RubyState
        A->>A: Read up to the limit and cancel on overflow
        A-->>R: Set the body span for this RubyState
    end
    opt Parse JSON
        R->>A: Frame offset, length and RubyState
        A-->>R: Write the result into the same state
    end
    opt Database access
        R->>A: Request a query via WIT
        A->>D: Execute SQL with this request's binding
        Note over A,R: Other states can run while awaiting a body or D1
        D-->>A: Result
        A-->>R: Resume the original RubyState
    end
    R-->>A: Status, headers, body bytes and text references
    A-->>W: Fetch Response
    W-->>C: HTTP response
```

The [articles API](../examples/articles-api/worker.mjs) shares one `app` per isolate and passes D1 on each call. Ruby interprets the path, checks the media type and chooses the response. The [generated JS](../build/rack_http.mjs) maps headers between Fetch and Rack and omits the body for HEAD, 204, 205 and 304. It uses byte ranges from the transferred response frame and inserts any text references at the specified positions.

In the default WasmGC build without `request_field_names`, the adapter keeps a snapshot of the request headers. It sends fields needed for input validation up front and looks up other HTTP headers synchronously on demand. `env.key?(key)` checks presence only. Each RubyState retains the string returned by `env[key]` so a literal lookup of the same key sees the same Ruby object. The Worker can enforce a [source policy](../examples/articles-api/same-origin.mjs) before dispatch.

Header lookup also affects how Rack interprets the request. For example, `Rack::Request#scheme` can use `Forwarded` or `X-Forwarded-Proto` when present. If the application relies on the public scheme or host, the Worker should strip untrusted forwarding headers or replace them with values from a trusted proxy before calling `app.fetch`. A closed `request_field_names` list can also exclude them. Lazy lookup does not authenticate a header.

With WasmGC, `deferBody: true` records a [pending body read](../src/fetch_input.wat) in RubyState. The adapter associates the stream with that same reference. When the compiled code needs the body, JSPI suspends execution for a single read of the full stream. If the body is unused, the stream stays unlocked. See [reading HTTP bodies](app.md#reading-http-bodies) for enforcing size limits before Ruby runs.

Cloudflare can start a new isolate in response to a request. In that case the first response includes module evaluation time. Creating the instance counts toward the [Worker startup time limit](https://developers.cloudflare.com/workers/platform/limits/#worker-startup-time).

Modules that use string builtins resolve `wasm:js-string` and string constants [at compile time](development.md#host-strings). Concatenation can keep intermediate strings as Wasm `externref` values.

### When Ruby code can delegate to the host

Rack query parsing, multipart parsing and URI decoding share a [delegation check](../src/host_delegation.rs) after Ruby method lookup. The compiler compares the bytecode of the resolved method and its nested blocks with [reference definitions](../src/contracts/delegated_methods.json). For regexp literals it normalizes path-dependent identifiers and checks the registered location, options, encoding and interpolation.

Each operation has additional requirements. For example, [URI decoding](../src/uri_host.rs) continues through ordinary Ruby analysis if the program replaces the internal `_decode_uri_component` method or its lookup table, even when the public method is unchanged. Setting `CHIBURU_URI_HOST=1` enables consideration of direct URI calls. Rack query parsing checks the URI decoder regardless of that setting.

Once these checks pass, the [shared call builder](../src/host.rs) derives argument types from the WIT schema and checks the order of parameters and result fields. Wasm code uses the host results to yield to Ruby blocks in order, raise exceptions at the corresponding point and update the Rack input position.

When a delegated operation declares a record for `E` in WIT `result<T, E>`, the [Wasm decoder](../src/wasm_host.rs) reads only the fields selected by the result tag. The Ruby adapter resumes on either outcome, so it can update state before raising an exception. An invalid reply or a rejected promise fails the host call itself and produces no failure record.

### Query decoding and Ruby block execution

**At build time**, the [compiler](../src/rack_query.rs) checks the implementations of `each_query_pair` and `unescape`, the separator and the limits. It emits a call to the [JS decoder](../compiler/ruby/host/query-service.mjs) when the caller uses the standard `&` separator and decoder and ignores the return value of the iterator. The compiler applies [ordinary loop analysis](../src/host_each.rs) to the caller's Ruby block and compiles it to Wasm.

**At request time**, consider the first call to `request.GET` with `tags%5B%5D=Ruby&tags%5B%5D=A+B`. Wasm calls [`query.parse`](../compiler/ruby/host/query.wit) once for the entire query. Both keys returned by JS are `tags[]`. Rack running in Wasm interprets `[]` as an array append.

With WasmGC, the [emitter](../src/wasm_host.rs) can evaluate the empty-input case after checking the arguments. The [adapter](../build/request_gc.mjs) records which packaged implementations this RubyState uses. For the standard parser, Wasm creates a fresh empty pair list and a nil error locally. Rack still updates its request cache. A replacement parser receives even an empty query and can return a different result or raise an error.

```mermaid
sequenceDiagram
    participant J as JS (Worker and app.mjs)
    participant W as Wasm (Rack and the app)
    J->>W: Request including QUERY_STRING
    W->>W: request.GET calls parse_nested_query
    W->>J: query.parse(input bytes, encoding, limits)
    J->>J: Check byte length, encoding and field count
    alt Limit exceeded
        J-->>W: err(message)
        W->>W: Raise QueryLimitError before iteration
    else Decoding result
        J->>J: Split and decode + and %
        J-->>W: ok(ordered pairs, optional decoding error)
        loop For each decoded pair
            W->>W: Run the block to expand the key
        end
        W->>W: Raise a pending error or cache the result
    end
```

On a decoding error, JS returns the pairs it decoded before the error. Wasm raises the pending error only if the block finishes processing all those pairs. An earlier `break`, `return` or exception takes precedence.

| Ruby method called with the same input | Result in Wasm |
|---|---|
| `parse_query_pairs` | `[["tags[]", "Ruby"], ["tags[]", "A B"]]` |
| `parse_query` | `{"tags[]" => ["Ruby", "A B"]}` |
| `parse_nested_query` | `{"tags" => ["Ruby", "A B"]}` |

When the block's only effect is to append each `[key, value]` to an initially empty array, the compiler reuses the returned pairs and omits the copy loop. This applies to `parse_query_pairs`.

### Rack form parsing

Two kinds of data cross the JS and Wasm boundary. The [adapter](../build/request_gc.mjs) retains the **original HTTP body** for each request. The JS parser returns **ordered key and value pairs** to Rack. Rack, compiled to Wasm, decides which names to expand into arrays and hashes.

The diagram follows the first call to `form_pairs` for a body of at least 64 bytes in an app using WasmGC and JS strings. Both JS participants run in the same Worker.

```mermaid
sequenceDiagram
    participant R as Rack (Wasm)
    participant A as Adapter (JS)
    participant P as Parser (JS)
    A->>R: new_ruby_state and input allocation
    A->>R: Record length and last byte with defer_body, then send fields
    A->>R: Run the app through wit_call
    R->>R: Check form type and input position
    R->>A: Mark the argument span with borrow-body
    R->>A: Call the WIT parse operation
    A->>A: Copy the saved body span into the parser argument
    alt URL-encoded
        A->>P: query.parse
        P-->>A: Byte pairs and any decoding error
    else Multipart
        A->>P: multipart.parse with Rack limits
        P->>P: Check headers and call Request.formData() if needed
        break Multipart parse failure
            P-->>A: Kind, message and bytes consumed
            A-->>R: Return the failure record to the same RubyState
            R->>R: Advance the input by bytes consumed and raise in Ruby
        end
        P-->>A: Text pairs and the new input position
    end
    A-->>R: Return the result to the same RubyState
    opt Multipart
        R->>R: Advance rack.input in Ruby
        R->>R: Set rack.tempfiles in parse_multipart
    end
    R->>R: Cache the pairs and expand names in POST
```

WIT defines the types of arguments and results exchanged between Wasm and JS. A frame holds the bytes used to pass these values. Before the [service call](../build/request_services.mjs), the [internal adapter operation](../build/request_text.mjs) `borrow-body` associates a span of the saved body with its four-byte length word in the argument frame. JS copies that span into an ordinary byte array for the parser.

| Boundary | Data passed | Receiver's work |
|---|---|---|
| HTTP → [Rack entry](../compiler/ruby/host/application.rb) | Environment fields and body | Build `env` and create `rack.input` with its own cursor |
| Rack → [query.parse](../compiler/ruby/host/query.wit) | String read from the current position, encoding, byte and parameter limits | [JS](../compiler/ruby/host/query-service.mjs) checks the limits and decodes `+` and `%`. It distinguishes a missing value in `flag` from an empty value in `flag=` |
| Rack → [multipart.parse](../compiler/ruby/host/multipart.wit) | Content-Type, Content-Length, body, start position, byte and part limits | [JS](../compiler/ruby/host/multipart-service.mjs) checks the boundary and UTF-8, then extracts text fields |
| JS → Rack | Pairs including duplicates | `form_pairs` caches the result. `POST` expands names. `params` uses `GET.merge(POST)` so form values take precedence |

For multipart, Rack’s compiled `Rack::Multipart.parse_multipart` reads the input, headers and options from `env`. When `Parser.parse` is asked for a list of pairs with the default settings, a [Ruby adapter](../compiler/ruby/host/multipart.rb) delegates body decoding to JS. JS returns the end position and the ordered pairs. The adapter advances the input by the difference with `input.read` and builds Rack’s `MultipartInfo`. Then `parse_multipart` assigns its `tmp_files` to `env["rack.tempfiles"]` and returns its `params`.

Deferring the byte transfer preserves the order in which Rack parses every field, even if the app reads only `params["title"]`. With `title=ok&unused=%ZZ`, decoding fails in `form_pairs`. With `title=ok&unused=1&unused[]=2`, collecting pairs succeeds and `POST` raises when it tries to use the same name for a string and an array.

For example, send these 65 bytes as a URL-encoded form. Rack saves the encoded string in `env["rack.request.form_vars"]`.

```text
tags%5B%5D=Ruby&tags%5B%5D=Wasm&title=%E6%B2%96%E7%B8%84+%26+Ruby
```

```ruby
request.form_pairs # => [["tags[]", "Ruby"], ["tags[]", "Wasm"], ["title", "沖縄 & Ruby"]]
request.POST       # => {"tags" => ["Ruby", "Wasm"], "title" => "沖縄 & Ruby"}
```

A second call to `form_pairs` in the same request returns the cached pairs. [Rack input bodies](strings.md#rack-input-bodies) follows the bytes of this example into Wasm. [Rack form compatibility](ruby-compatibility.md#rack-forms) covers trailing NULs and file parts.

### Ruby execution state and host bindings

With [WasmGC instance sharing](development.md#wasmgc-instance-sharing), the [host](../build/request_gc.mjs) uses one Wasm instance. It can create a [RubyState](../src/wasm_compact/request_gc/state.rs) with `new_ruby_state()` before providing any services or HTTP input. This GC struct owns the Ruby state that remains after compilation. Its fields hold

- a packed byte array for Ruby object data and I/O frames,
- [typed reference fields](strings.md#storing-text-in-wasmgc) when JS strings are enabled, and
- runtime values including the heap cursor, packaged service flags, a pending stream flag, the start and length of any deferred input, and a flag that limits Rack entry to one call per state.

The [initial byte capacity](../src/wasm_compact/request_gc.rs) depends on the app. The compiler uses the heap start, including initial data and zero-filled scratch space, leaves room for input and rounds up to a 4 KiB boundary. When an allocation exceeds capacity, the allocator uses the requested end and the current capacity to choose a new size in 16 KiB increments. A large allocation such as a request body can fit in one growth step. The byte array and text index grow together within the same RubyState, preserving existing offsets. The byte array is capped at 64 MiB.

For each Rack call, `app.mjs` passes a fresh state to `wit_call(p, n, state, host)`. The `host` argument is an `externref` containing only the external services the app uses. The articles API receives D1. The Sinatra blog receives D1 and Cloudflare Access. Apps without external services receive `null`. RubyState has no field for this binding. When JSPI suspends a call waiting for D1, the suspended stack retains the pair so calls can resume in any order.

The [compiler](../src/wasm_compact/request_gc.rs) propagates each operation's parameter requirements back to its callers. For example, a regexp match and a D1 query can both run in JavaScript and return WIT frames. A match needs only the supplied data. A query also needs permission to access a particular database.

| Operation in Wasm | Additional arguments |
|---|---|
| Pure computations and standard String Builtins | None |
| Heap access, body reads, [text transfer](strings.md#string-operations-and-io), regexp, JSON, URI, query and multipart processing | `state` |
| External services returning scalar values, such as a clock reading | `host` |
| External services returning WIT frames, including D1, Access and timestamps | `state` and `host` |

Private functions can pass many temporaries as arguments and write the results back to the same variables. If every call preserves this correspondence, the compiler can store variables that start at zero and have their final values discarded in a [WasmGC array](../src/wasm_compact/request_gc/frames.rs). For each variable the compiler follows the forwarding chain and weighs the bytes saved on arguments and results against the cost of array accesses. Frequently accessed variables can stay scalar. Repeated runs of adjacent array reads or writes can share a helper when the slot order matches. Each outer call creates a fresh array. RubyState retains no reference to it. The compiler uses the array only when it produces a smaller module than passing the values individually.

The function table is immutable after compilation. For indirect calls, the compiler groups targets by their original parameter and result types. Every target receives `state`. Only groups with a target that needs an external service pass `host` at every matching call site and table entry.

The [JS adapter](../build/request_gc.mjs) uses the active RubyState reference to find the WIT frame reader and writer, HTTP response builder and library implementations. An override supplied through `options.services` applies only to the corresponding invocation. Wasm passes external services directly to the [operation](../build/request_services.mjs) as an argument.

The WasmGC emitter registers only the function signatures used after adding these parameters. Multi-value blocks use the same type index space. Reads and writes in the packed array share checked accessors using the offset recorded on each instruction. For frequent operations such as reading a string header’s length, the emitter assigns a short function index to an accessor with that offset fixed.

### Linking external services

The [bundled service declarations](../runtime/host/services.json) and [application declarations](app.md#connect-an-application-defined-external-service) associate each WIT interface with a Ruby class, a JS factory, a binding key and a suspension policy. The [contract reader](../build/external_services.rb) derives the argument order, result types and import names. The [analyzer](../src/host.rs) records each external call as a separate event, including repeated reads with identical arguments. Application declarations can specify `row_maps`. Only bundled declarations may set `codec`.

The [packager](../build/external_services.mjs) selects adapters from the final Wasm imports. An unused interface adds no adapter or JSPI requirement. A complete override in `options.services` skips the default factory and binding lookup. An asynchronous override requires `asyncHost: true`. The compiler passes external services explicitly even if the default implementation is synchronous.

The app receives input through `call(env)` and returns a Rack response. When the app uses D1, JavaScript makes the database call and passes the result back to Wasm.

D1 and the [directory example](../validation/host-services/directory.json) use the same `row_maps` contract. The [build step](../build/row_map.rb) checks the key and value selectors against the field order and types in WIT. The [analyzer](../src/row_map.rs) propagates the selected value types plus `nil` for missing keys. The [storage planner](../src/wasm/field_storage.rs) keeps just the demanded values when only literal key reads can observe a row. Mutation or dynamic lookup requires a separate Hash for each row.

#### Sharing column layouts across rows

With WasmGC, the JS adapter and Wasm select a transfer format per operation on each request. For a multi-row list the [JS writer](../build/request_rows.mjs) builds a frame directly from the adapter's records. Each column carries only the value selected by its tag. The first row and each change of layout include the column count and the key and tag for each column. When keys, order and tags match the preceding row, the writer puts `0xffffffff` in place of the count and omits the keys and tags.

For example, two D1 rows have the following logical layout.

```text
2
  2           "id" 1 7   "title" 2 "Hello"
  0xffffffff         8             "World"
```

The [Wasm decoder](../src/wasm_host.rs) reuses the mapping from columns to storage only within this list. Each row has independent values. The 1 MiB limit includes omitted fields and referenced strings at their full WIT widths.

Linear memory, single rows, `share_layout: false`, overrides in `options.services`, operations without a free flag bit and ordinary direct Wasm calls use the public layout. Both formats yield the same Ruby Hash contents.

With linear memory, the Worker reuses the compiled Wasm module. The [host binding](../compiler/ruby/host/binding.mjs) resolves import names and WIT argument order once per module. Each request binds its own services and gets a fresh Wasm instance and [text reference table](strings.md).

### Object lifetime in RubyState

In `static-aot`, each Rack call runs the Ruby program once. **Objects in the initialization image remain alive for the entire execution of that RubyState.** All references to the same object see the same mutations within the request. Suspension while waiting for D1 preserves that lifetime. Whether the call returns or raises, the next call starts from the initialization image.

For example, suppose initialization stores `cache[key] = parser` in an `ObjectSpace::WeakMap`. If the pair is present in the image, looking up the same key returns the same parser even if no other reference keeps it alive. This also applies when the key itself comes from another WeakMap. [Type analysis](type-analysis.md) uses this property to read caches populated during initialization. Programs that depend on collection evicting entries can behave differently on CRuby.

This rule describes what Ruby code can observe. The compiler can omit unused objects and [materialize others on demand](../src/saved.rs). Objects created during the request can also be discarded when the call ends. The engine decides when WasmGC reclaims the storage.

`GC.start` returns `nil` without forcing collection. Chiburu never runs callbacks passed to `ObjectSpace.define_finalizer` in the compiler process, during the request or at request termination. Use `ensure` for required cleanup such as releasing external resources. See [Ruby compatibility](ruby-compatibility.md).

- [Web applications](app.md)
- [Cloudflare D1](cloudflare-d1.md)
- [Inspect build stages](development.md#inspect-build-stages)
