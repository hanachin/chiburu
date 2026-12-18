[日本語](type-analysis.ja.md)

# Type analysis for request handling

Chiburu's `static-aot` backend starts at the initialized Rack application's `call` method. It asks **what must remain in Wasm to handle requests that satisfy the input contract?** Type analysis is part of the symbolic execution that answers this question. The result is a `Plan` containing expressions, branches, effects, and functions needed at runtime.

## Why precision matters at the edge

On Cloudflare Workers, the size of the deployed Wasm, instance initialization time, and CPU time per request all matter. Shipping method tables for every Ruby class, constructing them at startup, and searching them on each call would incur costs in all three areas.

Chiburu uses the receiver's known class and identity together with the inheritance relationships and method definitions captured at initialization to resolve calls at build time. Once it knows the target, it can follow the body or use a matching built-in operation. Even when the value is unknown, knowing its type can eliminate tests and unreachable branches. Generating a separate body for every call can also inflate the Wasm. The analyzer determines which differences affect the result so it can share code where possible.

Ruby code can redefine core methods during initialization. In [src/admission.rs](../src/admission.rs), `Contracts::intrinsic` checks the assumptions of a built-in operation against the core baseline. A test in [tests/native_guards.rs](../tests/native_guards.rs) shows that changing an unused method leaves the check for `Integer#+` intact, while changing the body of `Integer#+` itself fails the check.

## From initialization to Wasm

| Stage | Implementation |
| --- | --- |
| Ruby initialization | [compiler/ruby/build/pipeline.rb](../compiler/ruby/build/pipeline.rb) and the `native_rite.rb` and `native_rite_runtime.rb` files in [compiler/ruby/capture/](../compiler/ruby/capture/) translate instructions from `mrbc` into Ruby and initialize the app inside CRuby's `Ruby::Box`. |
| Input preparation | [compiler/ruby/capture/preparation.rb](../compiler/ruby/capture/preparation.rb) and related files combine the core and app records. The `snapshot` in `prepared.json` contains initialized objects, classes, methods, closures, bytecode records called IREPs, and request input constraints. |
| Analysis entry | [build/native_static_pipeline.rb](../build/native_static_pipeline.rb) passes the input and `compiler/ruby/build/native-core-baseline.json` to [src/main.rs](../src/main.rs). Starting at `analyze_with_log` in [src/application.rs](../src/application.rs), the compiler checks core definitions and the entry point, then proceeds through `analyze_passes` and `analyze_entry`. |
| Symbolic execution | [src/machine.rs](../src/machine.rs) steps through instructions. In [src/symbolic.rs](../src/symbolic.rs), `analyze_work` processes paths and builds the control flow and functions in the `Plan` defined in [src/plan.rs](../src/plan.rs). |
| Code generation | Starting at `lower` in [src/wasm.rs](../src/wasm.rs), the compiler organizes the remaining control flow and lowers the required expressions to Wasm. See [Wasm generation and deployment size](architecture.md#wasm-generation-and-deployment-size) for function sharing and size comparisons. |

Ruby runs top-level gem and application code during [initialization](mruby.md). Rust's `Machine` starts from that state and examines instructions reachable from request handling at build time. No request samples enter type inference.

## What the analyzer tracks

Most of the Rust analysis modules sit directly under [src/](../src/). These files describe different aspects of the same request.

| Information | Files | Representation |
| --- | --- | --- |
| Dispatch and location | `world.rs`, `flow.rs`, `machine.rs` | `World::lookup` searches for methods. An IREP record ID and instruction position identify a program point. |
| Values and identity | `value.rs`, `state.rs` | `Value` distinguishes known integers and byte strings, references to saved objects (`Saved`), references to objects allocated during analysis (`Local`), and other values. Saved objects can change, so each path tracks heap writes. |
| Runtime values | `expr.rs`, `request_environment.rs`, `integer_limits.rs` | `Value::Dynamic { id, types }` carries an expression ID and a set of possible types. `Expressions::intern` gives identical expressions the same ID. A `Domain` can also describe string encoding, collections, and finite sets or intervals of integers. |
| Strings | `string_facts.rs`, `ascii_outputs.rs`, `heap_strings.rs` | Possible pairs of Ruby encoding and byte properties, path-specific ASCII proofs, and aliases and writes through the heap. |
| Path conditions | `branch_facts.rs`, `predicate_type_phi.rs`, `symbolic.rs` | Truth tests, nil checks, and comparisons with literals establish facts along a path. When a condition remains unknown, analysis follows the feasible paths. |
| Joins | `frame_liveness.rs`, `value_join.rs`, `local_join.rs`, `return_join.rs` | The analyzer identifies registers read later and merges values and continuations. Paths stay separate when a join cannot preserve aliasing, writes, or exceptions. |

For example, `ArticlesAPI#unmatched` in the [Articles API](../examples/articles-api/app.rb) reads `env["PATH_INFO"]` and tests `path == COLLECTION` and `path.start_with?(DETAIL)`. The [input settings](../examples/articles-api/build-options.json) require a UTF-8 string for `PATH_INFO`.

- Initialization establishes that `COLLECTION` is `"/api/articles"`. The path's contents depend on the request, but the compiler can select a string comparison without knowing the contents.
- `Types` is a bit set. A required string can use `BYTES`. A string that may be absent can use `OPTIONAL_BYTES` (`NIL | BYTES`). In the latter case, only paths that rule out nil can assume a string.
- If earlier conditions leave the comparison undecided, its expression and branch remain for runtime. Knowing the type of the path can still leave the response status open.

In the [Sinatra blog](../examples/sinatra-blog/app.rb), Mustermann builds its parameter conversion table on first use with `@param_converters ||= scan_params(to_ast)`. Route registration has already cached the syntax tree in an `ObjectSpace::WeakMap`. The key and tree [remain alive for the lifetime of each RubyState](architecture.md#object-lifetime-in-rubystate). When the lookup key is provably the same object as a saved key, [src/saved.rs](../src/saved.rs) returns a reference to the saved value. The analyzer follows that reference, accounting for writes along the current path, and folds the table construction. Static compilation declines lookups without a proven identity match and mutations of the map itself.

For methods that initialize a field with `@field ||= ...`, [src/memo_summaries.rs](../src/memo_summaries.rs) records the saved objects read, the return value and the instance variable writes. Another path or analysis pass can reuse that computation for the same method, receiver and arguments if the inputs are unchanged. Each replay recreates fresh objects on the current path and preserves aliases between the return value and the written fields. Changed inputs or effects outside this representation cause the analyzer to follow the method normally.

In `total = 7; items.each { |s| total += s.bytesize }`, the number of items can vary at runtime. Only `total` needs to pass from one iteration to the next. [src/arrays.rs](../src/arrays.rs) replaces one local in the immediate caller with a formal parameter and reads its value at each normal block exit. When all other observable state is invariant and no effects or exceptions remain, `Expr::Fold` carries the value in a Wasm local. An empty array leaves the initial value intact, and `each` returns the original array. For integer addition and subtraction, [src/integer_limits.rs](../src/integer_limits.rs) checks that intermediate values within each iteration also fit the integer representation. For straight-line additions and subtractions of integer literals or item byte lengths, [src/wasm.rs](../src/wasm.rs) keeps the accumulator in an `i64` local and boxes it once at loop exit.

[String analysis](../src/string_facts.rs) tracks three possible byte classes for each of UTF-8, US-ASCII and ASCII-8BIT. The classes are ASCII, valid UTF-8 containing non-ASCII characters, and invalid UTF-8. A branch joins the sets of pairs. In `flag ? "🍓" : "\xFF".b`, both arms satisfy Ruby’s `valid_encoding?`, but only the first can cross a WIT `string` boundary unchanged.

Results are shared within a query. A retag preserves the bytes, while a possible write through an alias invalidates content proofs. When the character count always equals the byte count, generated code can load the header. For proven UTF-8 it can [count continuation bytes in Wasm](../src/utf8_length.wat). The general scan counts each invalid byte as one character. See [Ruby string architecture](strings.md) for the storage choices.

## What a method needs from its caller

A `native` function in [src/recursive_methods.rs](../src/recursive_methods.rs) is a function the compiler extracts from Ruby bytecode. This term is separate from Ruby C extensions. The compiler may inline a body at its caller or create several functions for one IREP.

1. **Discover required fields.** [src/instance_projection.rs](../src/instance_projection.rs) selects the part of the receiver's state passed to a function. In [src/projection_reads.rs](../src/projection_reads.rs), `Contracts` records instance variable paths read and written per IREP. An omitted field has an unknown value. If the body needs it, `NeedProjection` requests the path and triggers another analysis attempt. `NeedEnvironment` collects dependencies on Rack environment keys.
2. **Decide whether calls can share a function.** The `compatible` check and the comparison of argument `kinds` cover the IREP and entry position, receiver state, argument kinds and arity, environment, exception context, and nonlocal exits. Even for arguments of the same class, a saved object's ID can affect the result.
3. **Stabilize recursive results.** When recursion widens the possible normal returns or exceptions, the analyzer revisits the body. The fixed point is reached when both stop growing. [src/native_admission.rs](../src/native_admission.rs) checks dependencies including callees. Incomplete discovery results stay out of the emitted program.

The analyzer retries locally when it can supply missing information there. When changes to function boundaries or shared representations invalidate the assumptions of a pass, `analyze_passes` starts again from the entry point. [src/recursive_methods/restart.rs](../src/recursive_methods/restart.rs) checks dependencies to determine which groups of functions remain reusable. [src/pure_summaries.rs](../src/pure_summaries.rs) reuses results of calls proven free of side effects.

### Object fields needed by delegated calls

Suppose `show(a, b)` calls `render(b.profile, a)` and `render` reads `@name` on its first argument. If `profile` reads `@profile`, then `show` needs `@profile.@name` on its second argument. The [callee analysis](../src/projection_reads/callees.rs) follows Ruby methods forward using the actual receiver classes. It then traces reads back through the argument and field mappings at each call to find the paths needed at the entry.

The compiler decides how far to trace reads separately from where to extract a function. For repeated calls along a single path, it weighs the decisions duplicated by inlining against the cost of calling a function and passing its inputs. A shared entry can still inline its delegates. Mutually exclusive arms and repeated iterations of a loop do not add copies of the same body. When each call copies the same local directly into the same scalar argument slot, the compiler leaves the first call inline so the caller can retain branch outcomes. It estimates savings on the remaining calls. The normal analysis checks whether the value is still the same.

The receiver and positional arguments share a graph of request-local instances that preserves aliases and cycles. If every normal exit returns the same input or one of its children, a path identifies the original object in each caller. The inferred paths are hints. Ordinary analysis checks the actual reads, writes and return values, requesting additional inputs as needed. If a call requires an effect that cannot cross the boundary, such as an unrepresented write through an argument, the compiler can analyze it inline.

### When calls can reuse an analyzed function

A method that takes a collection and a string and calls itself directly may receive `nil` on a recursive call. An alias can also change the string’s encoding with `force_encoding`. When runtime encodings are enabled, the analyzer checks one body that accepts either `nil` or a reference to the original String header at both the initial and recursive calls. If this proof succeeds, differences in the encoding known at each call site do not require separate functions.

[Integer field demand](../src/recursive_methods/cell_demands.rs) records which shared instance variables a method reads, which comparisons it folds and which values it may store. Each caller maps these requirements back from the callee’s parameters to the actual cells, even if constant folding removes the call.

For example, a method that starts by setting `@status = 500` can ignore whether the previous value was 201 or 409. A method that only tests `@status >= 400` can share a folded comparison when every candidate gives the same answer. Reading the value itself requires [checking the input range](../src/projection_reads.rs). All possible writes must fit the caller’s domain, including writes on exceptional exits. A recursive call whose proof is still open cannot establish that the old value is unused.

Suppose a field in the caller admits `1, 2, 3` and the last assignment set it to `1`. A body proved for `1, 2` can read that field if its writes also fit the caller’s range. A write through an alias or a branch join can invalidate the known value.

### Partitioning specializations by object graph

[Input set analysis](../src/recursive_methods/input_sets.rs) records the receiver and arguments of each call together, including calls that reused a body. [Graph normalization](../src/projection_reads/inputs.rs) uses the paths the method reads or writes and the indices assigned to objects within that call. For example, `f(a, a)` and `f(a, b)` have different graphs when `a` and `b` are distinct, even with equal field values. Cycles, classes, frozen state, missing fields and explicit `nil` are also significant.

For a fixed graph structure and call context, each row holds the values that can vary together. Read-only integer and boolean fields become parameters only when they differ within the group. More than six read-only integers can use a bounded interval. Strings with different encodings can share a body when the runtime can read the encoding. Existing shared cells retain their contracts.

Suppose a method tests `@status >= 400` and assigns `500` on another path. With initial values of `409` and `411`, the test is true both before and after the write. For fresh cells, the analyzer can check both calls with the candidate set `409, 411, 500`. An initial value of `201` stays in a separate group because the test can give either result. Each object keeps its own value and storage.

The [partition search](../src/recursive_methods/input_sets/minimum.rs) separates rows by the outcomes of observed cell comparisons. Within each such set, it finds the fewest groups that keep every cell within six candidate integers. The search starts at the largest lower bound across columns and tries assigning whole rows with increasing group counts. Identical input sets and tests give the same search order. The solver skips sets exceeding 64 rows or exhausting its search budget.

Minimality applies to the observed input set under the fixed graph structure, call context, comparison tests and available representations. The analyzer verifies calls, returns, writes and exceptions against the proposed body. The number of specializations in other methods and final Wasm size are outside this objective.

Arrays and hashes retain their proven boundary types and sharing relationships without recursively expanding their contents. Integer and String positional arguments participate in the row when [callee preflight](../src/projection_reads/callees.rs) selects object inputs. Other boundaries keep the positional argument kinds fixed.

[Pass scheduling](../src/application.rs) tries the proposed partitions on the next pass. Even a completed entry can get one more analysis when a proposal could reduce the observed body count. This can share a pass with heap encoding refinement. The compiler accepts this extra analysis only when dependencies close, the application has fewer native bodies, and the new pass visits no more instructions than the completed pass. Cumulative analysis work includes both passes.

The manifest lists the record, observed row count and proposed group count for each plan in `native_admission.graph_partitions`. Count the bodies in `native_recursive_functions` to measure actual specialization. When present, `graph_partition_replay` reports instruction visits before and after an accepted replay.

### Exception types and per-call results

For an exception passed directly, the analyzer [groups previously observed inputs](../src/recursive_methods/partitions.rs) whose effect-free exits return the same constant. For example, a handler lookup may return `false` for several exception classes. When another analysis pass is needed, it checks the body again over the combined inputs. If only tests of the exception selector remain and every path returns the same constant, the caller can use that result while preserving argument evaluation and required writes.

When the caller passes a private `[error]` array, a body can also handle inputs with different return types. For example, `error.is_a?(RangeError) ? error.message : false` returns only a string at a call known to pass a `RangeError`. The [return analysis](../src/recursive_methods/partitions.rs) works backward from normal exits to find which results each input can reach. It narrows the alternatives only at tests of the relevant exception selector and keeps both edges for unknown tests. The caller uses the types for the alternatives it passes, falling back to the full return type when the mapping is unknown.

Suppose `dispatch(error)` calls `handle([error])` and both methods only use `error.message`. Calls with different classes of `error.cause` can share one function for each method. For a single exception argument, passed directly or in a private one-element array, [src/native_arguments.rs](../src/native_arguments.rs) keeps only the presence of a cause in the parameter type. A nil cause stays distinct because re-raising can set it.

If the method raises a new exception wrapping the original, the caller substitutes the original cause type into its copy of the result summary. The runtime uses the existing exception pointer. When the body reads the cause or needs its type to prove a write safe, the analyzer retries with the concrete type.

Consider a method that stores its exception argument directly with `env['app.error'] = error`. If the entry calls it and the method does not need the old value, the [analyzer](../src/recursive_methods.rs) can treat the cell as a destination and share the function across calls with different previous exception types. The caller passes a tag identifying the concrete type including its cause chain. The function stores that tag alongside the original exception pointer. The manifest lists the keys under `forwarded_exception_stores`.

The caller keeps both the previous type and the argument type as possibilities for conditional writes and exceptional exits. When [every normal return establishes the same write](../src/binding_postconditions.rs), subsequent reads on the normal path can use the argument type alone. Reading the old value requires a concrete proof. If sharing fails and the only missing information is extra exception tags for already tagged cells, the analyzer inlines that call locally.

### Simplifying calls from Ruby method definitions

For `points >= 1 && points < 3`, [src/read_predicates.rs](../src/read_predicates.rs) resolves `points` for each receiver class and records the field and comparison expression. Each call reads the field from the current state. If all possible integers agree on the result of the whole expression, the analyzer can fold it. A subclass that overrides `points` to count reads takes the ordinary method path.

For Sinatra filters and responses, the analyzer inspects the Ruby method body and the values known on the current path. If it cannot establish the conditions below, it follows the instructions normally. The [regression tests](../validation/static_core_checks.rb) reproduce these patterns in small Ruby classes and compare the results with CRuby.

| Ruby operation | What the analyzer checks | What it can skip or share |
| --- | --- | --- |
| [`each` in a recursive walk through superclasses](../src/empty_iteration.rs) | Every array visited is empty and the walk has no other effects | Skip the block and preserve the original array as the return value of `each` |
| [`condition && predicate(*tuple)`](../src/guarded_call.rs) | The arguments can be expanded and the predicate returns a Boolean without side effects | Share the continuation of the short-circuit path and the path where the predicate returns false |
| [String computation followed by `entries[key] = text`](../src/assignment_prefix.rs) | The string can be computed independently of the receiver's state | Extract the computation into a shared function and run `entries` and `[]=` at the original call site |

[src/runtime_classes.rs](../src/runtime_classes.rs) considers direct subclasses of Hash that delegate key operations to `super`. One extra runtime tag is available for a shared Hash subclass. Classes using the same key conversion for reads and writes take priority. Only a unique candidate gets the tag. Key conversion and method lookup still use that class's Ruby definitions.

[src/heap_strings.rs](../src/heap_strings.rs) tracks the possible encodings of strings stored in shared arrays, hashes, function arguments and return values. If these facts narrow the possible encodings at a read, `heap_encoding_replay` can analyze the entry once more after convergence. The compiler accepts the result only if no unresolved dependencies remain and the observed encodings stay within the inferred bounds.

## Reusing analysis results across specializations

When the initialization snapshot and IREP map are unchanged, [src/admission.rs](../src/admission.rs) shares the results of comparing method bodies against the reference implementations of built-in operations. It records dependencies on child IREPs and fixed call targets. Each path checks those dependencies before using the operation.

[src/effect_join.rs](../src/effect_join.rs) shares the continuation after a branch. For example, calling a closure on just one path can restore a frame for variables saved at initialization. If [src/capture.rs](../src/capture.rs) verifies that the cells still hold their original values and no reference to the frame survives, the paths can agree even though only one restored the frame. Discarding a restored string reference also requires proof that the string was neither mutated nor frozen and that no callee retained it. Writes stay on their original paths. Different exception or block exit targets keep paths separate.

A join can preserve a type without preserving a value. For example, if each path gives `h[key]` a different string, [src/hash_read_facts.rs](../src/hash_read_facts.rs) can retain the String type. In `h[key] && f()`, evaluation always proceeds to the right operand. If the left operand is dead there, [src/runtime_hashes.rs](../src/runtime_hashes.rs) can skip the lookup. Returning `h[key] || f()` still requires the actual string.

[src/handler_flow.rs](../src/handler_flow.rs) suspends paths arriving at an exception handler while it looks for compatible paths to merge. Repeated merge attempts reuse a projection that drops dead registers and unreachable objects. The original state remains available for resumption. Two paths reaching the same handler can reference different objects, so each suspended path owns its projection and discards it when a merge changes its state.

## Measuring analysis work

A smaller partition can take more work to discover. The [work ledger](../src/convergence.rs) in `native_admission.work` counts every entry pass, including retries and optional replays even when the compiler discards the result. `work_attempts` gives the breakdown by pass. `analysis_instruction_visits` covers only the selected pass.

Set `CHIBURU_GRAPH_PARTITIONS=0` to build with input graph partitioning disabled. The manifest records this setting in `graph_partitions_enabled`. [Optimization models](optimization-models.md) describes the bounds on partitions and analysis work and gives examples of increases in Wasm size or executed instructions.

## Tracing an artifact back to the source

For an [Articles API build](../examples/articles-api/README.md#build-from-ruby-source), join `prepared.json` and `static/compiled/manifest.json` from the same `BUILD_DIR` by record ID. This Ruby snippet shows the fields Sinatra's routing depends on.

```ruby
require "json"

dir = ENV.fetch("BUILD_DIR")
snapshot = JSON.parse(File.read(File.join(dir, "prepared.json"))).fetch("snapshot")
manifest = JSON.parse(File.read(File.join(dir, "static/compiled/manifest.json")))
record = snapshot.fetch("methods").fetch("Sinatra::Base#process_route")
p manifest.fetch("native_admission").fetch("fields").fetch("reads").fetch(record.to_s)

bodies = manifest.fetch("native_recursive_functions").select { |f| f.fetch("record") == record }
p specializations: bodies.size, visits: bodies.sum { |f| f.fetch("instruction_visits") }
```

The read paths include `["@request", "@env"]` and `["@response", "@headers"]`. The latter means the method reads `@headers` on the object referenced by the receiver's `@response`. Record IDs can change between builds.

`specializations` counts the analyzed bodies for this method. `visits` sums the instruction visits recorded for those bodies. A shared body can explore more branches, so fewer specializations can still mean more analysis work. For an exception in a single-element array, `input_partitions`, when present, counts the input alternatives. Each pair in `return_partitions` maps an input tag to a bitmask of possible normal return types.

Build with `CHIBURU_STATIC_VERBOSE=1` to trace changes in the number of exception types, including cause chains, by record ID and environment key in `updates.environment_exception_shapes` on `pass_end` events.

| Manifest fields | Interpretation |
| --- | --- |
| `execution_backend`, `entry_fallback`, `runtime_dynamic_imports` | Check the backend first. With `--auto`, a static analysis refusal or exhausted budget can lead to another execution strategy in [src/returning_boundary/](../src/returning_boundary/). Ordinary host calls appear in `host_imports`. |
| `native_admission` | `passes` counts passes in the selected admission round. `fields.reads` and `fields.writes` record paths. `projection_retries` and `environment_batches` describe work to supply missing dependencies. |
| `native_recursive_functions[]` | Compare `arguments`, `instance_projection`, `environment_dependencies`, `return_types`, `exceptions`, and `fixed_point_passes` by `record`. When present, `forwarded_exception_cause` is the zero-based index of the argument whose cause type stays with the caller. Analysis functions need not correspond one-to-one to final Wasm functions. |
| `control_nodes` and `emitted_control_nodes`, `expression_nodes` and `live_expression_nodes` | Compare the graph constructed during analysis with the portion needed for emission. [src/cfg_sharing.rs](../src/cfg_sharing.rs) shares identical continuations. |
| `wasm_bytes` | This measures `application.wasm` at this stage. Measure `static/release/app.wasm` for the deployed size after further optimization. |

See [tests/native_guards.rs](../tests/native_guards.rs) for type checks and branches in small instruction sequences, [validation/static_core_checks.rb](../validation/static_core_checks.rb) for comparisons with CRuby, and [validation/method_reanalysis_checks.rb](../validation/method_reanalysis_checks.rb) for checks on reanalysis reporting.
